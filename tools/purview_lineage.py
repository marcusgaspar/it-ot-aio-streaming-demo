"""(OPCIONAL - GOV-004) Linhagem customizada da borda no Microsoft Purview Data Map (API Atlas).
Pre-requisito: conta Purview (data governance) ja existente no tenant - novas contas classicas nao podem mais ser criadas.
Cria tipos e entidades: OPC UA server -> asset -> topico UNS raw -> data flow graph -> topico ctx -> Event Hub -> Eventstream/Eventhouse.
   source infra/00-env.sh && PURVIEW_ACCOUNT=<conta> python tools/purview_lineage.py   (auth: az login, papel Data Curator)
Nomes (instancia, namespace, Event Hubs, workspace) lidos do ambiente: COMPANY, AIO_INST, ADR_NS, EH_NS, FABRIC_WS, FABRIC_EVENTHOUSE, UNS_ROOT.
"""
import os, requests
E_ = os.environ
CO = E_["COMPANY"]; INST = E_.get("AIO_INST", f"aio-{CO}"); ADR = E_.get("ADR_NS", f"adrns-{CO}")
EHNS = E_.get("EH_NS", f"ehns-{CO}"); WS = E_.get("FABRIC_WS", f"ws-{CO}-ot-streaming"); EVH = E_.get("FABRIC_EVENTHOUSE", f"eh-{CO}")
SIM = E_.get("SIM_IP", "10.50.0.4")
from azure.identity import DefaultAzureCredential
acct = os.environ["PURVIEW_ACCOUNT"]; base = f"https://{acct}.purview.azure.com/datamap/api/atlas/v2"; api = "?api-version=2023-09-01"
tok = DefaultAzureCredential().get_token("https://purview.azure.net/.default").token
H = {"Authorization": f"Bearer {tok}", "Content-Type": "application/json"}
T = lambda n: f"{CO}_{n}"
types = {"entityDefs": [
  {"name": T("opcua_server"), "superTypes": ["DataSet"]}, {"name": T("adr_asset"), "superTypes": ["DataSet"]},
  {"name": T("uns_topic"), "superTypes": ["DataSet"]}, {"name": T("event_hub"), "superTypes": ["DataSet"]},
  {"name": T("kql_table"), "superTypes": ["DataSet"]}, {"name": T("aio_dataflow"), "superTypes": ["Process"]}]}
print("typedefs:", requests.post(f"{base}/types/typedefs{api}", json=types, headers=H).status_code)
def ent(t, name, qn, guid): return {"typeName": t, "guid": guid, "attributes": {"name": name, "qualifiedName": qn}}
def proc(name, qn, guid, i, o): e = ent(T("aio_dataflow"), name, qn, guid); e["attributes"].update(inputs=[{"guid": i}], outputs=[{"guid": o}]); return e
U = f"{E_['UNS_ROOT']}/britador01"
E = [ent(T("opcua_server"), "OPC PLC (simulador OT)", f"opc.tcp://{SIM}:4840", "-1"),
     ent(T("adr_asset"), "britador01", f"adr://{ADR}/britador01", "-2"),
     ent(T("uns_topic"), f"{U}/raw", f"mqtt://{INST}/{U}/raw", "-3"),
     ent(T("uns_topic"), f"{U}/ctx", f"mqtt://{INST}/{U}/ctx", "-4"),
     ent(T("event_hub"), "uns-ctx", f"kafka://{EHNS}/uns-ctx", "-5"),
     ent(T("kql_table"), "silver_ctx", f"kusto://{EVH}/uns/silver_ctx", "-6"),
     proc("conector OPC UA", f"aio://{INST}/opcua/britador01", "-7", "-1", "-3"),
     proc("dfg-q-britador01", f"aio://{INST}/dfg-q-britador01", "-8", "-3", "-4"),
     proc("df-ctx-to-eh", f"aio://{INST}/df-ctx-to-eh", "-9", "-4", "-5"),
     proc("Eventstream es-uns", f"fabric://{WS}/es-uns", "-10", "-5", "-6")]
r = requests.post(f"{base}/entity/bulk{api}", json={"entities": E}, headers=H); print("entities:", r.status_code, r.text[:300])
