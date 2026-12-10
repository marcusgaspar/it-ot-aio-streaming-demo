"""Replay a partir do Event Hubs Premium (EVT-005 / DAT-006) sem tocar a OT.
   python eh_replay.py --hub uns-ctx --minutes 60             # relê a ultima hora (por tempo)
   python eh_replay.py --hub uns-canary --offset @earliest     # do inicio da retencao
Executar na VM cliente (source ~/corp-app.env; requer az login na VM) ou na estacao (source infra/00-env.sh). Auth: Entra ID.
Equivalente Kafka: kcat -C -b <ns>.servicebus.windows.net:9093 -t uns-ctx -o s@<epoch_ms> (SASL OAUTHBEARER)
"""
import argparse, datetime, os, collections
from azure.identity import DefaultAzureCredential
from azure.eventhub import EventHubConsumerClient
ap = argparse.ArgumentParser(); ap.add_argument("--hub", default="uns-ctx"); ap.add_argument("--minutes", type=int)
ap.add_argument("--offset", default=None); ap.add_argument("--cg", default="py-consumer"); ap.add_argument("--max", type=int, default=100000)
a = ap.parse_args()
ns = os.environ["EH_NS"] + ".servicebus.windows.net"
start = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=a.minutes)) if a.minutes else (a.offset or "-1")
cli = EventHubConsumerClient(ns, a.cg, a.hub, credential=DefaultAzureCredential())
stats = collections.Counter(); seen = [0]
def on_event(pc, ev):
    if ev is None: return
    seen[0] += 1; stats[ev.properties.get(b"uns_topic", b"?").decode() if ev.properties else "?"] += 1
    if seen[0] <= 3: print("exemplo:", ev.body_as_str()[:200], "| enqueued:", ev.enqueued_time)
    if seen[0] >= a.max: cli.close()
print(f"Replay de {a.hub} desde {start} ...")
with cli:
    import threading; threading.Timer(60, cli.close).start()
    cli.receive(on_event=on_event, starting_position=start, max_wait_time=15)
print("eventos relidos:", seen[0]); [print(f"  {k}: {v}") for k, v in stats.most_common(10)]
