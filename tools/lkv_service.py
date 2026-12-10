"""LKV service (cluster da instancia AIO, listener interno com SAT) - DAT-003 / EVT-004 / EVT-005
1) Assina a camada ctx do UNS (publicada pelos graphs de qualidade) e grava o ultimo valor por ativo no state store (chave lkv/<asset>)
   e no topico retido .../<asset>/state  -> consumidores tardios recebem o LKV sem tocar a OT.
2) Request/reply MQTT v5 (response topic + correlation data) em <empresa>/svc/lkv/request (LKV_REQUEST_TOPIC)  (padrao command executor do AIO SDK).
3) REST GET /assets/{asset}/lastvalue  (exposto pelo gateway self-hosted do API Management).
Producao: implementar com o AIO SDK (.NET/Go/Rust - command executor + state store client). Aqui: Python p/ agilidade da demo.
"""
import json, os, threading, time
from common import connect, pub_props, now_iso, company, lkv_request_topic, env
from statestore import StateStore
from fastapi import FastAPI, HTTPException
import uvicorn

UNS = os.environ.get("UNS_FILTER") or f"{company()}/+/+/+/+/+/+/ctx"
REQ = lkv_request_topic()
cache_hits = {"n": 0}

def serve_request(cl, p, payload):
    # executado fora da thread do loop MQTT (a leitura do state store espera uma resposta MQTT)
    rt = getattr(p, "ResponseTopic", None); corr = getattr(p, "CorrelationData", None)
    asset = json.loads(payload).get("asset")
    v = ss.get(f"lkv/{asset}")
    status, body = (200, v) if v else (404, json.dumps({"error": "asset sem LKV"}).encode())
    cache_hits["n"] += 1
    if rt: cl.publish(rt, body, qos=1, properties=pub_props(**{"CorrelationData": corr, "__stat": status}))

def on_message(cl, u, m):
    try:
        if m.topic.endswith("/ctx"):
            d = json.loads(m.payload); asset = d.get("asset") or m.topic.split("/")[-2]
            lkv = {"asset": asset, "sourceTs": d.get("sourceTs"), "seq": d.get("seq"), "measures": d.get("measures"),
                   "lkvUpdatedAt": now_iso(), "srcTopic": m.topic}
            body = json.dumps(lkv).encode()
            threading.Thread(target=ss.set, args=(f"lkv/{asset}", body), daemon=True).start()
            cl.publish(m.topic.rsplit("/", 1)[0] + "/state", body, qos=1, retain=True,
                       properties=pub_props(ContentType="application/json"))
        elif m.topic == REQ:
            threading.Thread(target=serve_request, args=(cl, m.properties, m.payload), daemon=True).start()
    except Exception as e:
        print("erro:", e, flush=True)

c = connect(client_id=os.environ.get("MQTT_CLIENT_ID", "lkv-svc"), on_message=on_message)
c.loop_start(); time.sleep(1)
ss = StateStore(client=c)
c.subscribe(UNS, qos=1); c.subscribe(f"$share/lkv/{REQ}", qos=1)

app = FastAPI(title=f"{env('COMPANY_DISPLAY') or company()} LKV API")
@app.get("/assets/{asset}/lastvalue")
def last_value(asset: str):
    v = ss.get(f"lkv/{asset}")
    if not v: raise HTTPException(404, "asset sem LKV")
    return json.loads(v)
@app.get("/healthz")
def health(): return {"ok": True, "rpc_served": cache_hits["n"]}

if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=int(os.environ.get("PORT", "8080")))
