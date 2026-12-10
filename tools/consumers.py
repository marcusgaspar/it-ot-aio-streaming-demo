"""Simula N consumidores corporativos (EVT-001/EVT-003): fan-out sem carga extra na fonte.
   python consumers.py --n 30 --topic "$COMPANY/+/+/+/+/+/+/ctx" [--shared grupoA]
"""
import argparse, threading, time, collections
from common import connect, company
ap = argparse.ArgumentParser(); ap.add_argument("--n", type=int, default=10); ap.add_argument("--topic", default=None)
ap.add_argument("--shared"); ap.add_argument("--prefix", default="corp-cons"); a = ap.parse_args(); a.topic = a.topic or f"{company()}/#"
counts = collections.Counter()
def mk(i):
    def on_msg(cl, u, m): counts[i] += 1
    c = connect(client_id=f"{a.prefix}-{i:03d}", on_message=on_msg)
    c.subscribe(f"$share/{a.shared}/{a.topic}" if a.shared else a.topic, qos=1); c.loop_start(); return c
clients = [mk(i) for i in range(a.n)]
while True:
    time.sleep(10); tot = sum(counts.values())
    print(f"{time.strftime('%X')} consumidores={a.n} msgs_10s={tot} media/consumidor={tot/max(a.n,1):.1f}", flush=True); counts.clear()
