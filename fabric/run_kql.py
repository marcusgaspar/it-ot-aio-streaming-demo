"""Executa comandos de gerenciamento KQL de um arquivo .kql no Eventhouse (um comando por bloco iniciado com '.').
   python run_kql.py <queryServiceUri> <database> 01-eventhouse.kql
Auth: az login (token para o URI do Eventhouse). Idempotente: "ja existe" conta como sucesso.
Sai com codigo 1 se algum comando falhar por outro motivo."""
import subprocess, sys, json, urllib.request, urllib.error, time
uri, db, path = sys.argv[1:4]
tok = subprocess.check_output(["az", "account", "get-access-token", "--resource", uri, "--query", "accessToken", "-o", "tsv"]).decode().strip()
cmds, cur = [], []
for line in open(path, encoding="utf-8"):
    if line.startswith("//") or not line.strip(): continue
    if line.startswith(".") and cur: cmds.append("".join(cur)); cur = []
    if line.startswith(".") or cur: cur.append(line)
if cur: cmds.append("".join(cur))
print(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}]     -> {len(cmds)} comandos KQL de {path}", flush=True)
errors = 0
for c in cmds:
    head = c.splitlines()[0][:100]
    req = urllib.request.Request(f"{uri}/v1/rest/mgmt", data=json.dumps({"db": db, "csl": c}).encode(),
        headers={"Authorization": f"Bearer {tok}", "Content-Type": "application/json; charset=utf-8"})
    try:
        urllib.request.urlopen(req).read(); print("        OK   ", head, flush=True)
    except urllib.error.HTTPError as e:
        body = e.read().decode()[:300]
        if "already exists" in body.lower() or "entityalreadyexists" in body.lower():
            print("        JA EXISTE", head, flush=True)
        else:
            errors += 1; print("        ERRO ", head, "->", body, flush=True)
sys.exit(1 if errors else 0)
