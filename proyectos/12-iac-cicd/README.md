# 12 · IaC y CI/CD para datos: módulos, estado remoto y GitHub Actions con OIDC

> **Estado:** 📝 solo código (`terraform validate` correcto en los 3 directorios, no desplegado) · **Motivo:** el bootstrap crea un proveedor OIDC y roles IAM a nivel de cuenta, y el workflow necesita configurar el repositorio de GitHub · **Coste si se despliega:** ≈ 0 (un bucket con unos KB de estado; GitHub Actions es gratis en repositorios públicos)

## El problema

Hasta el proyecto 11, cada `terraform apply` se lanzaba desde un portátil:

- **El estado:** vive en un fichero local. Si se pierde, Terraform "olvida" la infraestructura, y si dos personas aplican a la vez lo corrompen.
- **Las credenciales:** son las de quien ejecuta. Nadie revisa el plan antes de aplicar.
- **El código repetido:** el bucket seguro (privado, cifrado, solo TLS) se ha copiado en ocho proyectos. Un cambio de política obliga a editar ocho sitios.

Un equipo de datos necesita que la infraestructura cambie **solo** por pull request, con el plan revisado, análisis de seguridad automático y un despliegue sin claves guardadas.

## Herramientas y opciones

| Necesidad | Opciones | Cuándo elegir cada una |
|---|---|---|
| IaC | **Terraform**, AWS CDK, CloudFormation, Pulumi | Terraform: multicloud y el más pedido. CDK: equipos que prefieren TypeScript o Python. CloudFormation: nativo y sin estado que gestionar (ver [00-fundamentos](../00-fundamentos/)) |
| Estado remoto | **S3 con `use_lockfile`**, S3 + tabla DynamoDB, HCP Terraform | Desde Terraform 1.10, S3 bloquea de forma nativa con un fichero `.tflock`: la tabla de DynamoDB ya no hace falta (y está obsoleta) |
| Credenciales en CI | **OIDC** (rol temporal), claves de acceso en secretos | OIDC siempre: no hay nada que rotar ni que filtrar. Las claves largas son la causa número uno de incidentes |
| CI/CD | **GitHub Actions**, CodePipeline + CodeBuild, GitLab CI | Donde vive el código. CodePipeline si todo debe quedarse dentro de AWS |
| Análisis estático | **Checkov**, tfsec/Trivy, `terraform validate`, TFLint | Checkov: cientos de reglas de seguridad para AWS. TFLint: errores del proveedor y estilo |
| Reutilización | **Módulos locales**, registro privado, módulos públicos (terraform-aws-modules) | Módulos propios para los estándares de la empresa; públicos para piezas genéricas (VPC, EKS) |

## Qué se usa y por qué

- **Módulo `bucket-datos`:** el bucket seguro que se repetía en los proyectos 04 a 11, con validación del nombre, SSE-S3 o SSE-KMS con *bucket key*, versionado opcional y expiración por prefijo con un `dynamic` block. Un PR cambia el estándar para todos.
- **Bootstrap separado** (estado local, se aplica una vez con `aws login`): crea el bucket del estado (versionado, para recuperar un estado anterior) y la confianza OIDC con GitHub.
- **Dos roles para GitHub, con la condición `sub` exacta:**
  - `plan`: lo asume cualquier PR del repositorio, con `ReadOnlyAccess` más el estado.
  - `apply`: solo el entorno `produccion` de GitHub, que exige aprobación manual. Sus permisos están limitados a los servicios del laboratorio, a la región y a roles `dea-lab-*`.
  - Sin la condición `sub`, **cualquier repositorio de GitHub** podría asumir el rol.
- **`use_lockfile = true`** en el backend: el bloqueo de estado sin tabla de DynamoDB.
- **Workflow en 3 jobs:**
  - `calidad`: `fmt -check`, `validate` y Checkov, en todos los eventos.
  - `plan`: en los PR, con el plan comentado en el propio PR.
  - `apply`: en `main`, tras la aprobación del entorno.
  - `concurrency` impide dos applies a la vez y nunca corta uno a medias.
- **Seguridad del workflow:** la salida del plan llega al script por variable de entorno, no interpolada con `${{ }}`, para evitar inyección. Los ARN de los roles van en *variables* del repositorio porque no son secretos.

## Arquitectura

```
 Pull request ──► GitHub Actions
                   ├─ calidad: terraform fmt -check · validate · Checkov
                   └─ plan:  OIDC ──► sts:AssumeRoleWithWebIdentity (sub = repo:…:pull_request)
                              │         rol dea-lab-github-plan (ReadOnly + estado)
                              └─► comentario con el plan en el PR

 Merge a main ──► calidad ──► apply (environment: produccion, aprobación manual)
                              OIDC ──► rol dea-lab-github-apply (sub = repo:…:environment:produccion)
                              terraform apply

 Estado: s3://dea-lab-tfstate-<cuenta>-eun1/dea-lab/entorno-dev/terraform.tfstate  (+ .tflock)
         versionado · cifrado · solo TLS · bloqueo nativo
```

## Solución

| Ruta | Qué contiene |
|---|---|
| [modulos/bucket-datos/](modulos/bucket-datos/) | Módulo reutilizable del bucket seguro (variables con validación, salidas `id` y `arn`) |
| [bootstrap/main.tf](bootstrap/main.tf) | Bucket del estado (usa el módulo), proveedor OIDC de GitHub y roles `plan` y `apply` |
| [entorno-dev/main.tf](entorno-dev/main.tf) | Entorno de ejemplo con backend S3 y `use_lockfile`, que usa el módulo |
| [github-workflows/terraform.yml](github-workflows/terraform.yml) | Pipeline de calidad, plan y apply. Cópialo a `.github/workflows/` para activarlo |

```powershell
# 1. Una vez, con tus credenciales (estado local)
cd bootstrap
terraform init
terraform apply -var repositorio_github=<propietario>/<repositorio>

# 2. En GitHub: Settings > Environments > produccion (con revisores obligatorios)
#    Settings > Secrets and variables > Actions > Variables:
#    AWS_ROL_PLAN, AWS_ROL_APPLY, TF_BUCKET_ESTADO  (salidas del paso 1)

# 3. Copia github-workflows/terraform.yml a .github/workflows/ y abre un PR que toque entorno-dev/

# Prueba local del entorno con el estado remoto:
cd ..\entorno-dev
terraform init -backend-config="bucket=<bucket_estado>"
terraform plan
```

## Cómo comprobarlo

- **Bloqueo:** lanza `terraform plan` en dos terminales a la vez sobre `entorno-dev`. La segunda espera o falla con `Error acquiring the state lock`, y verás el fichero `terraform.tfstate.tflock` en el bucket mientras dura.
- **OIDC:** en CloudTrail, el apply aparece como `AssumeRoleWithWebIdentity` con el `sub` del entorno, sin ninguna clave de acceso.
- **Mínimo privilegio:** si un PR intenta un `apply`, el rol `plan` lo rechaza con `AccessDenied`. Si alguien intenta crear un rol que no empieza por `dea-lab-`, el rol `apply` también lo rechaza.
- **Checkov:** quita el `aws_s3_bucket_public_access_block` del módulo y el job `calidad` fallará antes de llegar al plan.

## Ejercicios propuestos

1. Migra el [proyecto 04](../04-ingesta-eventos/) al módulo `bucket-datos` y mueve su estado sin recrear el bucket (bloque `moved` o `terraform state mv`).
2. Añade un entorno `prod` con otro `key` de estado y un `tfvars` por entorno; reutiliza el mismo código.
3. Detecta la deriva (*drift*) con un workflow programado que ejecute `terraform plan -detailed-exitcode` cada noche.
4. Sustituye Checkov por políticas propias con OPA/Conftest (por ejemplo, "todo bucket debe tener la etiqueta `Project`").

## Conceptos DEA-C01

- IaC para pipelines de datos (CloudFormation, CDK, SAM, Terraform); repetibilidad entre entornos.
- CI/CD: CodePipeline, CodeBuild, CodeDeploy y alternativas como GitHub Actions; despliegue de jobs de Glue y Lambdas como código.
- Gestión de secretos y credenciales: roles, federación (OIDC/SAML), Secrets Manager frente a Parameter Store.
- Mínimo privilegio, límites de permisos (*permission boundaries*) y SCP en AWS Organizations.

## Limpieza

```powershell
cd entorno-dev; terraform destroy
cd ..\bootstrap; terraform destroy   # el bucket del estado está versionado: vacíalo (incluidas las versiones) antes
```
