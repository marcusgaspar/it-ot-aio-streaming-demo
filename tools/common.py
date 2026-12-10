"""Conexao MQTT v5 comum (paho-mqtt 2.x) para as ferramentas da demo.
Modos:
  X.509 (fora do cluster ou listener 8883):  MQTT_HOST, MQTT_PORT=8883, MQTT_CA, MQTT_CERT, MQTT_KEY
  SAT   (pod no cluster, listener default):  MQTT_HOST=aio-broker, MQTT_PORT=18883, MQTT_SAT=/var/run/secrets/tokens/broker-sat,
                                             MQTT_CA=/var/run/certs/ca.crt
"""
import os, ssl, time, uuid
import paho.mqtt.client as mqtt
from paho.mqtt.properties import Properties
from paho.mqtt.packettypes import PacketTypes

def env(k, d=None): return os.environ.get(k, d)

def cfg(k, d=None):
    """Le uma variavel obrigatoria do ambiente (no cluster: ConfigMap demo-config; na VM cliente: ~/corp-app.env)."""
    v = os.environ.get(k, d)
    if v is None:
        raise SystemExit(f"Variavel {k} nao definida. Na VM cliente: source ~/corp-app.env | no cluster: ConfigMap demo-config")
    return v

# Nomes derivados de COMPANY (mesmas regras de infra/00-env.sh)
def company(): return cfg("COMPANY").lower()
def uns_root(): return cfg("UNS_ROOT")
def spb_group(): return env("SPB_GROUP") or f"{company()}-{cfg('UNS_SITE')}"
def lkv_request_topic(): return env("LKV_REQUEST_TOPIC") or f"{company()}/svc/lkv/request"
def canary_prefix(): return env("UNS_CANARY_PREFIX") or f"{company()}/_canary"

def connect(client_id=None, clean_start=True, session_expiry=0, will=None, on_message=None, extra_connect_props=None):
    cid = client_id or env("MQTT_CLIENT_ID") or f"demo-{uuid.uuid4().hex[:8]}"
    c = mqtt.Client(callback_api_version=mqtt.CallbackAPIVersion.VERSION2, client_id=cid, protocol=mqtt.MQTTv5)
    ca = env("MQTT_CA")
    ctx = ssl.create_default_context(cafile=ca) if ca else ssl.create_default_context()
    if env("MQTT_CERT"):
        ctx.load_cert_chain(env("MQTT_CERT"), env("MQTT_KEY"))
    if env("MQTT_INSECURE_HOSTNAME", "0") == "1":
        ctx.check_hostname = False
    c.tls_set_context(ctx)
    props = Properties(PacketTypes.CONNECT)
    if session_expiry: props.SessionExpiryInterval = session_expiry
    for k, v in (extra_connect_props or {}).items():
        props.UserProperty = (k, v)
    if env("MQTT_SAT"):
        props.AuthenticationMethod = "K8S-SAT"
        props.AuthenticationData = open(env("MQTT_SAT"), "rb").read().strip()
    if will:
        topic, payload, qos, retain = will
        c.will_set(topic, payload, qos=qos, retain=retain)
    if on_message: c.on_message = on_message
    c.on_connect = lambda cl, u, f, rc, p: print(f"[{cid}] CONNACK {rc}", flush=True)
    c.on_disconnect = lambda cl, u, f, rc, p: print(f"[{cid}] DISCONNECT {rc}", flush=True)
    c.connect(env("MQTT_HOST", "aio-broker"), int(env("MQTT_PORT", "8883")), keepalive=30,
              clean_start=clean_start, properties=props)
    return c

def pub_props(**user):
    p = Properties(PacketTypes.PUBLISH)
    for k, v in user.items():
        if k == "MessageExpiryInterval": p.MessageExpiryInterval = int(v)
        elif k == "ResponseTopic": p.ResponseTopic = v
        elif k == "CorrelationData": p.CorrelationData = v
        elif k == "ContentType": p.ContentType = v
        else: p.UserProperty = (k, str(v))
    return p

def now_iso(): return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + f".{int(time.time()*1000)%1000:03d}Z"
