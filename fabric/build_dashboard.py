"""Build a Fabric Real-Time Dashboard definition without modifying any cloud resource."""

from __future__ import annotations

import argparse
import base64
from dataclasses import dataclass
import json
from pathlib import Path
import re
from urllib.parse import urlsplit
import uuid


# No GoF pattern applies: fixed layout data is combined with a validated query catalogue.
@dataclass(frozen=True)
class Tile:
    key: str
    title: str
    page: int
    position: tuple[int, int, int, int]
    value_column: str | None = None
    series_column: str | None = None


PAGES = ("Operacao dos ativos", "Qualidade e ingestao", "Saude ponta a ponta")
TILES = (
    Tile("assets", "Ativos: ultimo valor e frescor", 0, (0, 0, 12, 4)),
    Tile("crusher-current", "Corrente - britador (A)", 0, (0, 4, 6, 5), "Corrente_A"),
    Tile("crusher-rpm", "Rotacao - britador (RPM)", 0, (6, 4, 6, 5), "RPM"),
    Tile("conveyor-temperature", "Temperatura normalizada - transportador (C)", 0, (0, 9, 6, 5), "Temperatura_C"),
    Tile("conveyor-load", "Carga - transportador (t/h)", 0, (6, 9, 6, 5), "Carga_tph"),
    Tile("ingestion-rate", "Mensagens recebidas por classe / minuto", 1, (0, 0, 6, 6), "Mensagens", "Classe"),
    Tile("quality", "Qualidade: saidas validas e rejeitadas", 1, (6, 0, 6, 6)),
    Tile("quarantine", "Quarentena: payload e motivo", 1, (0, 6, 12, 6)),
    Tile("edge-aggregate", "Ultimo KPI de 1 minuto calculado na borda", 1, (0, 12, 6, 5)),
    Tile("events", "Ultimos eventos recebidos", 1, (6, 12, 6, 5)),
    Tile("canary-health", "Canario de ingestao: estado e ultima chegada", 2, (0, 0, 12, 4)),
    Tile("latency", "Latencia p95: origem ate ingestao no Eventhouse", 2, (0, 4, 6, 6), "Latencia_p95_ms", "Ativo"),
    Tile("canary-progress", "Canario: progresso da sequencia", 2, (6, 4, 6, 6), "Sequencia"),
    Tile("timestamp-coverage", "Cobertura de timestamps e relogio", 2, (0, 10, 6, 6)),
    Tile("canary-continuity", "Canario: continuidade do intervalo observado", 2, (6, 10, 6, 6)),
)


def load_queries(path: Path | None = None) -> dict[str, str]:
    path = path or Path(__file__).with_name("05-dashboard-queries.kql")
    parts = re.split(r"^// @tile ([a-z0-9-]+)\s*$", path.read_text(encoding="utf-8"), flags=re.MULTILINE)
    queries: dict[str, str] = {}
    for key, query in zip(parts[1::2], parts[2::2]):
        if key in queries or not query.strip():
            raise ValueError(f"Consulta ausente ou duplicada: {key}")
        if re.search(r"^\s*\.", query, flags=re.MULTILINE):
            raise ValueError(f"Comando de gerenciamento nao permitido: {key}")
        if not all(name in query for name in ("_startTime", "_endTime")):
            raise ValueError(f"Filtro de tempo ausente: {key}")
        queries[key] = query.strip()
    if set(queries) != {tile.key for tile in TILES}:
        raise ValueError("O catalogo KQL nao corresponde aos blocos do dashboard.")
    return queries


def build_dashboard(cluster_uri: str, workspace_id: str, database_id: str, title: str) -> dict[str, object]:
    parsed = urlsplit(cluster_uri)
    if (parsed.scheme != "https" or not parsed.hostname
            or not parsed.hostname.endswith(".kusto.fabric.microsoft.com")
            or parsed.path not in ("", "/") or parsed.query or parsed.fragment
            or parsed.username or parsed.password or parsed.port is not None):
        raise ValueError("Informe o queryServiceUri HTTPS do Eventhouse, sem caminho ou credenciais.")
    workspace_id = str(uuid.UUID(workspace_id))
    try:
        database_id = str(uuid.UUID(database_id))
    except ValueError as error:
        raise ValueError("A fonte nativa Fabric exige o ID do item KQLDatabase, nao o nome do banco.") from error
    if not title.strip():
        raise ValueError("Titulo obrigatorio.")
    queries = load_queries()
    source_id = str(uuid.uuid4())
    page_ids = [str(uuid.uuid4()) for _ in PAGES]
    dashboard_queries = []
    dashboard_tiles = []
    for tile in TILES:
        query_id = str(uuid.uuid4())
        dashboard_queries.append({
            "id": query_id,
            "text": queries[tile.key],
            "dataSource": {"kind": "inline", "dataSourceId": source_id},
            "usedVariables": ["_startTime", "_endTime"],
        })
        options: dict[str, object] = {
            "hideLegend": tile.series_column is None,
            "crossFilterDisabled": True,
            "drillthroughDisabled": True,
        }
        if tile.value_column:
            options.update({"xColumn": "Tempo", "yColumns": [tile.value_column],
                            "seriesColumns": [tile.series_column] if tile.series_column else []})
        x, y, width, height = tile.position
        dashboard_tiles.append({
            "id": str(uuid.uuid4()), "title": tile.title, "pageId": page_ids[tile.page],
            "queryRef": {"kind": "query", "queryId": query_id},
            "layout": {"x": x, "y": y, "width": width, "height": height},
            "visualType": "line" if tile.value_column else "table",
            "visualOptions": options,
        })
    return {
        "$schema": "https://dataexplorer.azure.com/static/d/schema/52/dashboard.json",
        "schema_version": "52",
        "title": title,
        "autoRefresh": {"enabled": True, "defaultInterval": "30s", "minInterval": "30s"},
        "baseQueries": [],
        "dataSources": [{
            "id": source_id, "name": "Demo - Eventhouse", "scopeId": "kusto-trident",
            "kind": "kusto-trident", "clusterUri": cluster_uri.rstrip("/"),
            "database": database_id, "workspace": workspace_id,
        }],
        "pages": [{"id": page_id, "name": name} for page_id, name in zip(page_ids, PAGES)],
        "tiles": dashboard_tiles,
        "queries": dashboard_queries,
        "parameters": [{
            "id": str(uuid.uuid4()), "kind": "duration", "displayName": "Periodo",
            "description": "Intervalo das consultas. Frescor e comparado com o relogio atual.",
            "beginVariableName": "_startTime", "endVariableName": "_endTime",
            "defaultValue": {"kind": "dynamic", "count": 15, "unit": "minutes"},
            "showOnPages": {"kind": "all"},
        }],
    }


def creation_payload(dashboard: dict[str, object]) -> dict[str, object]:
    encoded = base64.b64encode(json.dumps(dashboard, ensure_ascii=True).encode()).decode("ascii")
    return {
        "displayName": dashboard["title"],
        "description": "OT/IT demo: ativos, qualidade e saude de ingestao. Atualizacao 30s.",
        "definition": {"parts": [{
            "path": "RealTimeDashboard.json", "payloadType": "InlineBase64", "payload": encoded,
        }]},
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cluster-uri", required=True)
    parser.add_argument("--workspace-id", required=True)
    parser.add_argument("--database-id", required=True,
                        help="ID do item KQLDatabase no Fabric, nao seu nome de exibicao.")
    parser.add_argument("--title", default="OT-IT Streaming Demo")
    parser.add_argument("--output", type=Path, required=True,
                        help="Arquivo JSON local fora do repositorio; contem referencias do ambiente.")
    args = parser.parse_args()
    destination = args.output.resolve()
    root = Path(__file__).resolve().parents[1]
    if destination.is_relative_to(root):
        parser.error("Salve o JSON gerado fora do repositorio para nao publicar referencias do ambiente.")
    dashboard = build_dashboard(args.cluster_uri, args.workspace_id, args.database_id, args.title)
    with destination.open("x", encoding="utf-8") as stream:
        json.dump(dashboard, stream, indent=2, ensure_ascii=True)
        stream.write("\n")
    print(f"JSON gerado: {destination}. Nenhum recurso de nuvem foi criado ou alterado.")


if __name__ == "__main__":
    main()
