#!/usr/bin/env bash
set -Eeuo pipefail

# Noor Mining Live + SRBMiner-MULTI + SkyPool XMR
# Public-safe installer: asks for a fresh Noor enrollment token at runtime.

PANEL_URL="http://209.151.144.244:2086"
SRB_VERSION="3.9.3"
SRB_URL="https://github.com/doktor83/SRBMiner-Multi/releases/download/${SRB_VERSION}/SRBMiner-Multi-${SRB_VERSION//./-}-Linux.tar.gz"
SRB_MD5="e4e3ac2ad1e2a795642ab3bcfb9a9d70"
POOL_HOST="auto.skypool.xyz"
POOL_PORT="6666"
DEFAULT_POOL_USER="SKYP94cow9w0"

say(){ echo -e "\n[SKYPOOL] $*"; }
die(){ echo "[ERROR] $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "Root se run karein: sudo bash SKYPOOL.sh"
command -v apt-get >/dev/null || die "Ubuntu/Debian required."
export DEBIAN_FRONTEND=noninteractive

say "Noor panel enrollment token enter karein (fresh token use karein)."
read -r -s -p "Noor ENROLL TOKEN: " ENROLL_TOKEN
echo
[[ ${#ENROLL_TOKEN} -ge 20 ]] || die "Enrollment token invalid/too short."

read -r -p "SkyPool username/wallet [${DEFAULT_POOL_USER}]: " POOL_USER
POOL_USER="${POOL_USER:-$DEFAULT_POOL_USER}"
[[ "$POOL_USER" =~ ^[A-Za-z0-9._:-]{3,180}$ ]] || die "Pool username mein unsupported characters hain."

CPU_THREADS="$(nproc)"
read -r -p "CPU threads [${CPU_THREADS}]: " THREAD_INPUT
CPU_THREADS="${THREAD_INPUT:-$CPU_THREADS}"
[[ "$CPU_THREADS" =~ ^[0-9]+$ ]] && (( CPU_THREADS >= 1 && CPU_THREADS <= $(nproc) )) || die "CPU thread count 1 se $(nproc) ke darmiyan hona chahiye."

HOST="$(hostname -s | tr -cd 'A-Za-z0-9._-' | cut -c1-40)"
HOST="${HOST:-worker}"
WORKER="${POOL_USER}.${HOST}"

say "Packages install ho rahe hain..."
apt-get update -y
apt-get install -y ca-certificates curl wget tar gzip python3 python3-venv python3-pip procps util-linux

say "Old XMRig/Kryptex miner stop/remove..."
systemctl stop xmrig.service 2>/dev/null || true
systemctl disable xmrig.service 2>/dev/null || true
systemctl stop xmrig 2>/dev/null || true
systemctl disable xmrig 2>/dev/null || true
pkill -x xmrig 2>/dev/null || true
sleep 1
rm -f /etc/systemd/system/xmrig.service /lib/systemd/system/xmrig.service
rm -rf /root/xmrig /opt/xmrig /usr/local/bin/xmrig
systemctl daemon-reload
systemctl reset-failed xmrig.service 2>/dev/null || true

say "SRBMiner ${SRB_VERSION} download/verify..."
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
curl -fL --retry 4 --retry-delay 2 "$SRB_URL" -o "$TMP/srbminer.tar.gz"
echo "${SRB_MD5}  $TMP/srbminer.tar.gz" | md5sum -c - >/dev/null || die "SRBMiner archive MD5 checksum mismatch."
mkdir -p /opt/srbminer
tar -xzf "$TMP/srbminer.tar.gz" -C "$TMP"
BIN="$(find "$TMP" -type f -name 'SRBMiner-MULTI' -perm /111 | head -n1)"
[[ -n "$BIN" ]] || BIN="$(find "$TMP" -type f -name 'SRBMiner-MULTI' | head -n1)"
[[ -n "$BIN" ]] || die "Archive mein SRBMiner-MULTI binary nahi mili."
install -m 0755 "$BIN" /opt/srbminer/SRBMiner-MULTI
chmod -R a+rX /opt/srbminer

say "SRBMiner systemd service configure..."
cat >/etc/systemd/system/srbminer.service <<EOF
[Unit]
Description=SRBMiner-MULTI SkyPool XMR Miner
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/srbminer
ExecStart=/opt/srbminer/SRBMiner-MULTI --algorithm randomx --pool stratum+tcp://${POOL_HOST}:${POOL_PORT} --wallet ${WORKER} --password x --cpu-threads ${CPU_THREADS} --disable-gpu --api-enable --api-port 21550 --log-file /var/log/srbminer.log --log-file-mode 1
Restart=always
RestartSec=10
Nice=-5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

# Reserve a sensible number of 2 MiB huge pages without overcommitting small VMs.
RAM_KB="$(awk '/MemTotal/ {print $2}' /proc/meminfo)"
if (( RAM_KB >= 8192*1024 )); then HP=3072
elif (( RAM_KB >= 4096*1024 )); then HP=1024
else HP=0
fi
if (( HP > 0 )); then
  cat >/etc/sysctl.d/90-srbminer-hugepages.conf <<EOF
vm.nr_hugepages=${HP}
EOF
  sysctl --system >/dev/null 2>&1 || true
fi

say "Noor panel agent install/update..."
mkdir -p /opt/mining-fleet-agent
python3 -m venv /opt/mining-fleet-agent/venv
/opt/mining-fleet-agent/venv/bin/pip install --disable-pip-version-check -q psutil

cat >/opt/mining-fleet-agent/agent.py <<'PYAGENT'
#!/usr/bin/env python3
import os, time, json, platform, subprocess, urllib.request, uuid, re
from pathlib import Path

PANEL=os.environ["PANEL_URL"].rstrip("/")
TOKEN_FILE=Path("/etc/noor-fleet-agent.token")
PCID_FILE=Path("/etc/noor-fleet-agent.id")
SRB_URL="http://127.0.0.1:21550"

def request(url, data=None, token=None, method=None):
    raw=None if data is None else json.dumps(data).encode()
    headers={"Content-Type":"application/json"}
    if token: headers["Authorization"]="Bearer "+token
    req=urllib.request.Request(url,data=raw,headers=headers,method=method)
    with urllib.request.urlopen(req,timeout=6) as r:
        body=r.read()
        return json.loads(body) if body else {}

def run(cmd, timeout=15):
    try:
        return subprocess.run(cmd,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,
                              text=True,timeout=timeout).stdout.strip()
    except Exception as e:
        return str(e)

def num(v):
    try:
        if isinstance(v, (int,float)): return float(v)
        if isinstance(v,str):
            m=re.search(r"[-+]?[0-9]*\.?[0-9]+",v.replace(",",""))
            return float(m.group()) if m else 0.0
    except Exception: pass
    return 0.0

def find_values(obj, wanted):
    found=[]
    if isinstance(obj,dict):
        for k,v in obj.items():
            if k.lower().replace("_","").replace("-","") in wanted:
                n=num(v)
                if n: found.append(n)
            found.extend(find_values(v,wanted))
    elif isinstance(obj,list):
        for v in obj: found.extend(find_values(v,wanted))
    return found

def read_srbminer():
    empty={"hashrate":0,"hashrate10":0,"hashrate60":0,"hashrate15m":0,
           "accepted":0,"rejected":0,"mining":False}
    try:
        with urllib.request.urlopen(SRB_URL,timeout=3) as r: d=json.loads(r.read())
        # SRBMiner JSON API versions vary slightly; support common field names.
        hs=d.get("hashrate", d.get("hash_rate", d.get("hashrates", 0)))
        if isinstance(hs,dict):
            h10=num(hs.get("10s",hs.get("10",hs.get("short",0))))
            h60=num(hs.get("60s",hs.get("60",hs.get("medium",0))))
            h15=num(hs.get("15m",hs.get("900",hs.get("long",0))))
        elif isinstance(hs,list):
            vals=[num(x) for x in hs]
            h10=vals[0] if len(vals)>0 else 0
            h60=vals[1] if len(vals)>1 else h10
            h15=vals[2] if len(vals)>2 else h60
        else:
            h10=num(hs); h60=h10; h15=h10
        if not max(h10,h60,h15):
            vals=find_values(d,{"hashrate","hashrate10","hashrate60","hashrate15m","totalhashrate"})
            if vals: h10=h60=h15=max(vals)
        good=int(max(find_values(d,{"accepted","sharesaccepted","sharesgood","acceptedshares"}),default=0))
        bad=int(max(find_values(d,{"rejected","sharesrejected","rejectedshares"}),default=0))
        return {"hashrate":h60 or h10,"hashrate10":h10,"hashrate60":h60,
                "hashrate15m":h15,"accepted":good,"rejected":bad,
                "mining":bool(max(h10,h60,h15)>0),"srbminer_api":True}
    except Exception:
        return empty

def collect_stats():
    s=read_srbminer()
    try:
        active=subprocess.run(["systemctl","is-active","--quiet","srbminer"]).returncode==0
        s["mining"]=bool(active and s.get("hashrate",0)>0)
        s["srbminer_service_active"]=active
    except Exception: s["srbminer_service_active"]=False
    try:
        import psutil
        s["cpu"]=psutil.cpu_percent(interval=None)
        vm=psutil.virtual_memory()
        s["ram_used"]=round(vm.used/1024**3,1)
        s["ram_total"]=round(vm.total/1024**3,1)
        s["uptime"]=str(int(time.time()-psutil.boot_time()))+" sec"
    except Exception:
        s.update({"cpu":0,"ram_used":0,"ram_total":0,"uptime":"unknown"})
    return s

def main():
    pcid=PCID_FILE.read_text().strip() if PCID_FILE.exists() else str(uuid.uuid4())
    PCID_FILE.write_text(pcid); PCID_FILE.chmod(0o600)
    token=TOKEN_FILE.read_text().strip() if TOKEN_FILE.exists() else ""
    if not token:
        d=request(PANEL+"/agent/register",{"enroll_token":os.environ["ENROLL_TOKEN"],
                  "id":pcid,"name":platform.node()},method="POST")
        token=d["token"]
        TOKEN_FILE.write_text(token); TOKEN_FILE.chmod(0o600)
    print("Noor Mining Live SRBMiner agent started for",pcid,flush=True)
    last_logs=[]
    while True:
        try:
            stats=collect_stats()
            try:
                cmd_data=request(PANEL+"/agent/command",token=token,method="GET")
                cmd=cmd_data.get("command")
                mapping={"start":["systemctl","start","srbminer"],
                         "stop":["systemctl","stop","srbminer"],
                         "restart":["systemctl","restart","srbminer"],
                         "reboot":["systemctl","reboot"]}
                if cmd in mapping:
                    result=run(mapping[cmd])
                    request(PANEL+"/agent/command-result",
                            {"id":cmd_data.get("id"),"command":cmd,"status":"sent",
                             "result":result or "command executed"},token,method="POST")
            except Exception as e: print("Command channel:",e,flush=True)
            raw=run(["journalctl","-u","srbminer","-n","8","--no-pager","-o","cat"])
            lines=[x.strip() for x in raw.splitlines() if x.strip()]
            new_logs=[{"level":"SRBMINER","message":x[-280:]} for x in lines if x not in last_logs]
            last_logs=lines[-8:]
            request(PANEL+"/agent/heartbeat",{"stats":stats,"logs":new_logs[-5:]},token,method="POST")
        except Exception as e: print("Panel connection:",e,flush=True)
        time.sleep(8)

if __name__=="__main__": main()
PYAGENT
chmod 0755 /opt/mining-fleet-agent/agent.py

cat >/etc/mining-fleet-agent.env <<EOF
PANEL_URL=${PANEL_URL}
ENROLL_TOKEN=${ENROLL_TOKEN}
EOF
chmod 600 /etc/mining-fleet-agent.env
unset ENROLL_TOKEN

cat >/etc/systemd/system/mining-fleet-agent.service <<'EOF'
[Unit]
Description=Noor Mining Live Fleet Agent (SRBMiner)
After=network-online.target srbminer.service
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/mining-fleet-agent.env
ExecStart=/opt/mining-fleet-agent/venv/bin/python /opt/mining-fleet-agent/agent.py
Restart=always
RestartSec=8
User=root
ProtectSystem=off

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable srbminer.service mining-fleet-agent.service
systemctl restart srbminer.service
sleep 3
systemctl restart mining-fleet-agent.service

say "Installation complete. Services status:"
systemctl --no-pager --full status srbminer.service mining-fleet-agent.service || true
echo
echo "Pool: ${POOL_HOST}:${POOL_PORT}"
echo "Worker: ${WORKER}"
echo "Threads: ${CPU_THREADS}"
echo "SRBMiner API: http://127.0.0.1:21550"
echo "Noor panel: ${PANEL_URL}"
echo "Logs: journalctl -u srbminer -f"
echo "Agent: journalctl -u mining-fleet-agent -f"
