"""Consulta y evaluación de la Knowledge Base del laboratorio.

    python consultar.py --kb <id> --pregunta "¿Cómo deduplica Firehose en Iceberg?"           # RAG completo
    python consultar.py --kb <id> --pregunta "..." --solo-recuperar --proyecto 06             # solo búsqueda, filtrada
    python consultar.py --kb <id> --evaluar                                                    # acierto en top-k

Requiere boto3 y credenciales con bedrock:Retrieve, bedrock:RetrieveAndGenerate y bedrock:InvokeModel.
"""
import argparse
import json
from pathlib import Path

import boto3

REGION = "eu-north-1"
MODELO = f"arn:aws:bedrock:{REGION}::foundation-model/amazon.nova-lite-v1:0"  # barato y bajo demanda en la región

cliente = boto3.client("bedrock-agent-runtime", region_name=REGION)


def recuperar(kb: str, pregunta: str, k: int = 3, proyecto: str | None = None) -> list[dict]:
    """Búsqueda semántica: devuelve los k fragmentos más parecidos con su puntuación y metadatos."""
    config = {"numberOfResults": k}
    if proyecto:
        config["filter"] = {"equals": {"key": "proyecto", "value": proyecto}}
    r = cliente.retrieve(
        knowledgeBaseId=kb,
        retrievalQuery={"text": pregunta},
        retrievalConfiguration={"vectorSearchConfiguration": config},
    )
    return [
        {
            "proyecto": x.get("metadata", {}).get("proyecto"),
            "puntuacion": round(x.get("score", 0), 3),
            "texto": x["content"]["text"][:160].replace("\n", " "),
        }
        for x in r["retrievalResults"]
    ]


def responder(kb: str, pregunta: str, modelo: str = MODELO) -> dict:
    """RAG completo: recupera, añade los fragmentos al prompt y genera una respuesta con citas."""
    r = cliente.retrieve_and_generate(
        input={"text": pregunta},
        retrieveAndGenerateConfiguration={
            "type": "KNOWLEDGE_BASE",
            "knowledgeBaseConfiguration": {
                "knowledgeBaseId": kb,
                "modelArn": modelo,
                "retrievalConfiguration": {"vectorSearchConfiguration": {"numberOfResults": 4}},
            },
        },
    )
    fuentes = sorted(
        {
            ref.get("metadata", {}).get("carpeta", "?")
            for cita in r.get("citations", [])
            for ref in cita.get("retrievedReferences", [])
        }
    )
    return {"respuesta": r["output"]["text"], "fuentes": fuentes}


def evaluar(kb: str, fichero: Path, k: int = 3) -> dict:
    """Acierto en top-k y MRR: ¿aparece el proyecto esperado entre los k primeros fragmentos, y en qué posición?"""
    casos = json.loads(fichero.read_text(encoding="utf-8"))
    aciertos, rr, detalle = 0, 0.0, []
    for caso in casos:
        proyectos = [x["proyecto"] for x in recuperar(kb, caso["pregunta"], k)]
        posicion = proyectos.index(caso["proyecto"]) + 1 if caso["proyecto"] in proyectos else None
        aciertos += posicion is not None
        rr += 1 / posicion if posicion else 0
        detalle.append({"esperado": caso["proyecto"], "obtenidos": proyectos, "posicion": posicion})
    return {"casos": len(casos), f"acierto_top{k}": aciertos / len(casos), "mrr": round(rr / len(casos), 3), "detalle": detalle}


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--kb", required=True, help="ID de la Knowledge Base (salida knowledge_base_id de Terraform)")
    p.add_argument("--pregunta")
    p.add_argument("--proyecto", help="filtra por metadato, p. ej. 07")
    p.add_argument("--k", type=int, default=3)
    p.add_argument("--solo-recuperar", action="store_true")
    p.add_argument("--evaluar", action="store_true")
    a = p.parse_args()

    if a.evaluar:
        salida = evaluar(a.kb, Path(__file__).with_name("preguntas_eval.json"), a.k)
    elif a.solo_recuperar:
        salida = recuperar(a.kb, a.pregunta, a.k, a.proyecto)
    else:
        salida = responder(a.kb, a.pregunta)
    print(json.dumps(salida, ensure_ascii=False, indent=2))
