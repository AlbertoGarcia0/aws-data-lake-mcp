"""El mismo pipeline que workflow/ventas_diarias.yaml.tftpl, escrito como DAG de Python para MWAA aprovisionado
(o cualquier Airflow 2.x/3.x con el proveedor apache-airflow-providers-amazon).

Lo que Python permite y el YAML de MWAA Serverless no: callbacks de fallo, catchup, max_active_runs,
dagrun_timeout, tags y lógica en el propio fichero (aquí, la plantilla SQL compartida y el cálculo de nombres).
Solo código: no se ha desplegado (un entorno aprovisionado cobra por hora aunque no ejecute nada).
"""
from datetime import datetime, timedelta

from airflow import DAG
from airflow.models import Variable
from airflow.providers.amazon.aws.operators.athena import AthenaOperator
from airflow.providers.amazon.aws.operators.sns import SnsPublishOperator
from airflow.providers.amazon.aws.sensors.s3 import S3KeySensor

# Variables de Airflow (en MWAA, mejor respaldadas por Secrets Manager o Parameter Store)
BUCKET = Variable.get("dea_lab_13_bucket", default_var="dea-lab-13-<cuenta>-eun1")
BASE_DATOS = Variable.get("dea_lab_13_base_datos", default_var="dea_lab_13_lake")
WORKGROUP = Variable.get("dea_lab_13_workgroup", default_var="dea-lab-13-etl")
TOPIC_ARN = Variable.get("dea_lab_13_topic_arn", default_var="")


def avisar_fallo(context):
    """Callback de fallo: en Serverless no existe; allí se usa EventBridge sobre el estado de la ejecución."""
    SnsPublishOperator(
        task_id="aviso_fallo",
        target_arn=TOPIC_ARN,
        subject="dea-lab-13: carga de ventas FALLIDA",
        message=f"Falló {context['task_instance'].task_id} en la carga del {context['ds']}.",
    ).execute(context)


por_defecto = {
    "retries": 2,
    "retry_delay": timedelta(seconds=30),
    "retry_exponential_backoff": True,  # no admitido en Serverless
    "execution_timeout": timedelta(minutes=10),
    "on_failure_callback": avisar_fallo,
}

with DAG(
    dag_id="dea_lab_13_ventas",
    schedule="9 4 * * *",  # 04:09 UTC
    start_date=datetime(2026, 12, 1),
    catchup=False,  # no rellenar días pasados al activar el DAG
    max_active_runs=1,  # dos cargas del mismo día a la vez romperían el DELETE + INSERT
    dagrun_timeout=timedelta(hours=1),
    default_args=por_defecto,
    tags=["dea-lab", "ventas"],
) as dag:

    def athena(task_id: str, sql: str) -> AthenaOperator:
        return AthenaOperator(task_id=task_id, query=sql, database=BASE_DATOS, workgroup=WORKGROUP, sleep_time=3)

    esperar_fichero = S3KeySensor(
        task_id="esperar_fichero",
        bucket_name=BUCKET,
        bucket_key="landing/ventas/fecha_carga={{ ds }}/ventas.csv",
        poke_interval=60,
        timeout=60 * 60,
        mode="reschedule",  # libera el worker entre comprobaciones
        retries=0,
    )

    crear_tabla_raw = athena("crear_tabla_raw", f"""
        CREATE EXTERNAL TABLE IF NOT EXISTS raw_ventas (
          fecha string, producto string, categoria string, cantidad string, precio string, ciudad string)
        PARTITIONED BY (fecha_carga string)
        ROW FORMAT DELIMITED FIELDS TERMINATED BY ','
        LOCATION 's3://{BUCKET}/landing/ventas/'
        TBLPROPERTIES ('skip.header.line.count'='1', 'projection.enabled'='true',
          'projection.fecha_carga.type'='date', 'projection.fecha_carga.format'='yyyy-MM-dd',
          'projection.fecha_carga.range'='2026-01-01,NOW',
          'storage.location.template'='s3://{BUCKET}/landing/ventas/fecha_carga=${{fecha_carga}}/')""")

    crear_tabla_curada = athena("crear_tabla_curada", f"""
        CREATE TABLE IF NOT EXISTS ventas (
          fecha date, producto string, categoria string, cantidad int,
          precio decimal(10,2), importe decimal(12,2), ciudad string, fecha_carga string)
        PARTITIONED BY (fecha_carga)
        LOCATION 's3://{BUCKET}/curated/ventas/'
        TBLPROPERTIES ('table_type'='ICEBERG', 'format'='parquet')""")

    borrar_carga = athena("borrar_carga", "DELETE FROM ventas WHERE fecha_carga = '{{ ds }}'")

    insertar_carga = athena("insertar_carga", """
        INSERT INTO ventas
        SELECT DISTINCT TRY_CAST(fecha AS date), producto, categoria, TRY_CAST(cantidad AS int),
          TRY_CAST(precio AS decimal(10,2)),
          CAST(TRY_CAST(cantidad AS int) * TRY_CAST(precio AS decimal(10,2)) AS decimal(12,2)),
          ciudad, fecha_carga
        FROM raw_ventas
        WHERE fecha_carga = '{{ ds }}' AND TRY_CAST(fecha AS date) IS NOT NULL
          AND TRY_CAST(cantidad AS int) > 0 AND TRY_CAST(precio AS decimal(10,2)) > 0""")

    control_calidad = athena("control_calidad", """
        SELECT CAST(CASE WHEN filas > 0 AND nulos = 0 AND importes_malos = 0 THEN '1' ELSE 'CALIDAD_KO' END AS integer)
        FROM (SELECT count(*) AS filas, count_if(producto IS NULL OR ciudad IS NULL) AS nulos,
                     count_if(importe <= 0) AS importes_malos
              FROM ventas WHERE fecha_carga = '{{ ds }}')""")
    control_calidad.retries = 0

    notificar = SnsPublishOperator(
        task_id="notificar",
        target_arn=TOPIC_ARN,
        subject="dea-lab-13: carga de ventas OK",
        message="La carga del {{ ds }} pasó el control de calidad.",
    )

    esperar_fichero >> [crear_tabla_raw, crear_tabla_curada] >> borrar_carga >> insertar_carga >> control_calidad >> notificar
