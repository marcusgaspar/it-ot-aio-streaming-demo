"""Gateway Sparkplug B simulado (VM do simulador OT) (INT-002). Publica no broker do no AIO (MQTT_HOST, MQTTS 8883, mTLS ot-spb-gw).
   Edge node: spBv1.0/<SPB_GROUP>/{NBIRTH|NDATA|NDEATH}/gw-ot01 ; device transportador02 (DBIRTH/DDATA)
   NDEATH e registrado como Will -> o broker publica ao perder o gateway (kill -9 / desligar a VM).
Requer sparkplug_b_pb2.py gerado do proto oficial Eclipse Tahu:
   curl -LO https://raw.githubusercontent.com/eclipse-tahu/tahu/master/sparkplug_b/sparkplug_b.proto
   protoc --python_out=. sparkplug_b.proto
"""
import os, random, time, math
import sparkplug_b_pb2 as spb
from common import connect, spb_group

GROUP, NODE, DEV = spb_group(), "gw-ot01", "transportador02"
NS = f"spBv1.0/{GROUP}"
RATE = float(os.environ.get("SPB_RATE_S", "1"))
seq = 0; bdseq = int(time.time()) % 256
METRICS = [("velocidade_mps", 1, spb.Float), ("carga_tph", 2, spb.Float), ("temp_motor_F", 3, spb.Float), ("seq", 4, spb.UInt64)]

def payload(with_names, values=None):
    global seq
    p = spb.Payload(); p.timestamp = int(time.time() * 1000); p.seq = seq; seq = (seq + 1) % 256
    for name, alias, dtype in METRICS:
        if values is None or name in values:
            m = p.metrics.add(); m.alias = alias; m.datatype = dtype; m.timestamp = p.timestamp
            if with_names: m.name = name
            v = (values or {}).get(name, 0)
            if dtype == spb.UInt64: m.long_value = int(v)
            else: m.float_value = float(v)
    return p

def death():
    p = spb.Payload(); p.timestamp = int(time.time() * 1000)
    m = p.metrics.add(); m.name = "bdSeq"; m.datatype = spb.UInt64; m.long_value = bdseq
    return p.SerializeToString()

c = connect(client_id=f"{GROUP}-{NODE}", clean_start=True, will=(f"{NS}/NDEATH/{NODE}", death(), 1, False))
c.loop_start(); time.sleep(1)
nb = spb.Payload(); nb.timestamp = int(time.time() * 1000); nb.seq = 0; seq = 1
m = nb.metrics.add(); m.name = "bdSeq"; m.datatype = spb.UInt64; m.long_value = bdseq
c.publish(f"{NS}/NBIRTH/{NODE}", nb.SerializeToString(), qos=0)
c.publish(f"{NS}/DBIRTH/{NODE}/{DEV}", payload(True).SerializeToString(), qos=0)
n = 0
while True:
    n += 1; t = time.time()
    vals = {"velocidade_mps": 3.2 + 0.2 * math.sin(t / 30), "carga_tph": 1800 + random.uniform(-80, 80),
            "temp_motor_F": 150 + 10 * math.sin(t / 120) + random.uniform(-1, 1), "seq": n}
    c.publish(f"{NS}/DDATA/{NODE}/{DEV}", payload(False, vals).SerializeToString(), qos=int(os.environ.get("SPB_QOS", "1")))
    time.sleep(RATE)
