"""Injeta mensagens fora do contrato no UNS raw (MOD-006): campo ausente, tipo errado, JSON invalido.
   python bad_publisher.py britador01
"""
import json, sys, time
from common import connect, now_iso, uns_root
asset = sys.argv[1] if len(sys.argv) > 1 else "britador01"
T = f"{uns_root()}/{asset}/raw"
c = connect(client_id="bad-publisher"); c.loop_start(); time.sleep(1)
cases = {
  "campo_ausente": {"seq": {"Value": 1, "SourceTimestamp": now_iso()}, "rpm": {"Value": 900}},
  "tipo_errado":   {"seq": {"Value": "dez"}, "corrente_motor_a": {"Value": "alto"}, "vibracao_mm_s": {"Value": 2.1}, "rpm": {"Value": 900}},
}
for k, v in cases.items():
    c.publish(T, json.dumps(v), qos=1, retain=False); print("enviado:", k)
c.publish(T, b"{nao-e-json", qos=1, retain=False); print("enviado: json_invalido")
time.sleep(2)
