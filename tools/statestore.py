"""Cliente minimo do state store do AIO (protocolo RESP3 sobre MQTT v5) - LKV.
Uso CLI:  python statestore.py get lkv/britador01 | set chave valor | del chave
Protocolo: learn.microsoft.com/azure/iot-operations/develop-edge-apps/reference-state-store-protocol
"""
import sys, time, uuid, threading
from common import connect, pub_props

INVOKE = "statestore/v1/FA9AE35F-2F64-47CD-9BFF-08E2B32A0FE8/command/invoke"

def _bulk(s: bytes) -> bytes: return b"$%d\r\n%s\r\n" % (len(s), s)
def _cmd(*parts) -> bytes:
    parts = [p if isinstance(p, bytes) else str(p).encode() for p in parts]
    return b"*%d\r\n" % len(parts) + b"".join(_bulk(p) for p in parts)

def _parse(resp: bytes):
    if resp.startswith(b"+"): return resp[1:].split(b"\r\n")[0].decode()
    if resp.startswith(b"-"): raise RuntimeError(resp[1:].split(b"\r\n")[0].decode())
    if resp.startswith(b":"): return int(resp[1:].split(b"\r\n")[0])
    if resp.startswith(b"$-1"): return None
    if resp.startswith(b"$"):
        n, rest = resp[1:].split(b"\r\n", 1); return rest[:int(n)]
    return resp

class StateStore:
    def __init__(self, client=None, client_id=None):
        self.c = client or connect(client_id=client_id); self.cid = self.c._client_id.decode()
        self.resp_topic = f"clients/{self.cid}/services/statestore/_any_/command/invoke/response"
        self.pending, self.counter = {}, 0
        prev = self.c.on_message
        def on_msg(cl, u, m):
            if m.topic == self.resp_topic:
                corr = getattr(m.properties, "CorrelationData", None)
                if corr in self.pending: self.pending[corr][1] = m.payload; self.pending[corr][0].set()
            elif prev: prev(cl, u, m)
        self.c.on_message = on_msg
        self.c.subscribe(self.resp_topic, qos=1)
        if not self.c.is_connected(): self.c.loop_start(); time.sleep(1)

    def _hlc(self):  # Hybrid Logical Clock exigido no SET: {wallClockMs}:{counter}:{nodeId}
        self.counter += 1
        return f"{int(time.time()*1000):015d}:{self.counter:05d}:{self.cid}"

    def call(self, payload: bytes, timeout=5):
        corr = uuid.uuid4().bytes; ev = threading.Event(); self.pending[corr] = [ev, None]
        self.c.publish(INVOKE, payload, qos=1,
                       properties=pub_props(**{"ResponseTopic": self.resp_topic, "CorrelationData": corr, "__ts": self._hlc()}))
        if not ev.wait(timeout): raise TimeoutError("state store sem resposta")
        return _parse(self.pending.pop(corr)[1])

    def get(self, k): return self.call(_cmd("GET", k))
    def set(self, k, v): return self.call(_cmd("SET", k, v))
    def delete(self, k): return self.call(_cmd("DEL", k))

if __name__ == "__main__":
    op, key = sys.argv[1], sys.argv[2]
    ss = StateStore(client_id=None)
    if op == "get":
        v = ss.get(key); print(v.decode() if isinstance(v, bytes) else v)
    elif op == "set": print(ss.set(key, sys.argv[3]))
    elif op == "del": print(ss.delete(key))
