#!/usr/bin/env bash
# Debian/Ubuntu 新机。可选 SERVER_ADDR、REALITY_PORT、PANEL_PORT、SNI、SSH_PORT
set -Eeuo pipefail
umask 022
die(){ echo "错误：$*" >&2; exit 1; }
(( EUID == 0 )) || die "请用 sudo bash reality.sh 执行"
source /etc/os-release
[[ $ID == ubuntu || $ID == debian ]] && [[ -d /run/systemd/system ]] || die "需要使用 systemd 的 Debian 或 Ubuntu"
exec 9>/run/reality-deploy.lock
flock -n 9 || die '已有部署任务运行中'
app=/usr/local/x-ui
db=/etc/x-ui
unit=/etc/systemd/system/x-ui.service
info=/root/reality-info.txt
for f in "$app" "$db" "$unit" /usr/lib/systemd/system/x-ui.service /lib/systemd/system/x-ui.service "$info"; do
  [[ ! -e $f && ! -L $f ]] || die "检测到 $f，避免覆盖，已退出。已有部署请查看 $info"
done
p=${REALITY_PORT:-443}
web=${PANEL_PORT:-18443}
sshport=${SSH_PORT:-22}
sni=${SNI:-www.apple.com}
for n in "$p" "$web" "$sshport"; do
  [[ $n =~ ^[1-9][0-9]{0,4}$ ]] && (( n <= 65535 )) || die "端口无效"
done
[[ $p != "$web" && $p != "$sshport" && $web != "$sshport" ]] || die "端口不能重复"
arch=$(dpkg --print-architecture)
case $arch in
amd64) target=64
  ui_sha=a210908eedf717627dcc8d409f9fa3783748ca080acae131815a0c55d3883bd9
  core_sha=70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e ;;
arm64) target=arm64-v8a
  ui_sha=51b54a0199d037f100f60a4fe2ceca4634182e17f701fb76ba11ca13a6f82af0
  core_sha=8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6 ;;
*) die "仅支持 amd64 和 arm64" ;;
esac
echo "1/4 安装依赖"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl python3 iproute2 procps kmod
for n in "$p" "$web"; do
  listeners=$(ss -H -ltn "sport = :$n")
  [[ -z $listeners ]] || die "TCP $n 已被占用"
done
addr=${SERVER_ADDR:-}
if [[ -z $addr ]]; then
  addr=$(curl -q -4fsS --max-time 10 https://api.ipify.org) || die "无法获取公网地址，请指定 SERVER_ADDR"
fi
python3 - "$addr" "$sni" <<'PY'
import ipaddress,re,sys
def domain(s):
    return '.' in s and len(s)<=253 and all(re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?',v) for v in s.split('.'))
try: ipaddress.ip_address(sys.argv[1])
except ValueError:
    if not domain(sys.argv[1]): sys.exit('SERVER_ADDR 格式错误')
if not domain(sys.argv[2]): sys.exit('SNI 格式错误')
PY
curl -q -sSI --tlsv1.3 --max-time 15 "https://$sni/" >/dev/null || die "目标站 TLS 连接失败，请更换 SNI"
umask 077
export PYTHONUTF8=1
tmp=$(mktemp -d)
created=0
installed=0
cleanup(){
  rc=$?
  trap - EXIT
  set +e
  if (( rc && created && ! installed )); then
    if (( created >= 3 )) && [[ -f $unit ]]; then
      systemctl disable --now x-ui.service
      rm -f "$unit"
      systemctl daemon-reload
    fi
    rm -rf -- "$app"
    if (( created >= 2 )); then rm -rf -- "$db"; fi
    rm -f "$info"
    echo "安装失败，已尝试清理本次新建的面板和数据库。" >&2
  fi
  rm -rf -- "$tmp"
  exit "$rc"
}
trap cleanup EXIT
cd "$tmp"
echo "2/4 下载并校验 x-ui 和 Xray"
fetch(){
  curl -q -fsSL --proto '=https' --retry 3 --connect-timeout 15 --max-time 300 "$1" -o "$2"
  echo "$3  $2" | sha256sum -c -
}
fetch "https://github.com/FranzKafkaYu/x-ui/releases/download/0.3.4.4/x-ui-linux-$arch.tar.gz" ui.tgz "$ui_sha"
fetch "https://github.com/XTLS/Xray-core/releases/download/v26.12.22/Xray-linux-$target.zip" core.zip "$core_sha"
tar -xzf ui.tgz --no-same-owner
core=bin/xray-linux-$arch
python3 - "x-ui/$core" <<'PY'
import sys,zipfile,shutil
with zipfile.ZipFile('core.zip') as z, z.open('xray') as src, open(sys.argv[1],'wb') as dst:
    shutil.copyfileobj(src,dst)
PY
chmod 700 x-ui/x-ui "x-ui/$core"
"x-ui/$core" version
echo "3/4 创建面板、REALITY 入站和用户"
mkdir -m 700 "$app"
created=1
mkdir -m 700 "$db"
created=2
cp -a x-ui/. "$app/"
cd "$app"
./x-ui setting -port "$web"
echo
python3 - "$core" "$addr" "$sni" "$p" "$web" "$sshport" "$info" <<'PY'
import sys,sqlite3,secrets,json,subprocess,uuid
core,host,sni,p,web,sshport,info=sys.argv[1:]
keys=subprocess.check_output([core,'x25519'],text=True)
k=dict(line.split(': ',1) for line in keys.splitlines() if ': ' in line)
priv,pub=k['PrivateKey'],k['Password (PublicKey)']
uid,sid=str(uuid.uuid4()),secrets.token_hex(8)
user,pw='admin',secrets.token_urlsafe(18)
flow='xtls-rprx-vision'
client=dict(id=uid,flow=flow,email='reality01',enable=True,totalGB=0,expiryTime=0,limitIp=0)
settings=dict(clients=[client],decryption='none')
stream=dict(network='tcp',security='reality',tcpSettings=dict(header=dict(type='none')),
    realitySettings=dict(show=False,xver=0,dest=sni+':443',serverNames=[sni],privateKey=priv,shortIds=[sid],
    settings=dict(publicKey=pub,fingerprint='chrome',serverName=sni,spiderX='/')))
db=sqlite3.connect('/etc/x-ui/x-ui.db')
with db:
    if db.execute('select value from settings where key="webPort"').fetchone()!=(web,): sys.exit('面板端口初始化失败')
    if db.execute('update users set username=?,password=? where id=1',(user,pw)).rowcount!=1: sys.exit('面板用户初始化失败')
    db.execute("delete from settings where key='webListen'")
    db.execute("insert into settings(key,value) values('webListen','127.0.0.1')")
    iid=db.execute("""insert into inbounds(user_id,up,down,total,remark,enable,expiry_time,autoreset,ip_alert,ip_limit,listen,port,protocol,settings,stream_settings,tag,sniffing)
        values(1,0,0,0,'REALITY',1,0,0,0,0,'0.0.0.0',?,'vless',?,?,?,?)""",
        (int(p),json.dumps(settings),json.dumps(stream),'inbound-'+p,'{"enabled":false,"destOverride":["http","tls"]}')).lastrowid
    db.execute("insert into client_infos(inbound_id,enable,email,up,down,total,expiry_time) values(?,1,?,0,0,0,0)",(iid,client['email']))
if ':' in host: host='['+host+']'
with open(info,'x') as f:
    print(f"请在自己的电脑上运行（按实际情况替换 SSH 用户和端口）\nssh -p {sshport} -N -L {web}:127.0.0.1:{web} root@{host.strip('[]')}\n保持 SSH 连接，打开 http://127.0.0.1:{web}/\n用户名 {user}\n密码 {pw}\n请在云安全组和防火墙放行 TCP {p}，无需开放面板端口。\n客户端导入链接",file=f)
    print(f'vless://{uid}@{host}:{p}?encryption=none&security=reality&type=tcp&flow={flow}&sni={sni}&fp=chrome&pbk={pub}&sid={sid}&spx=%2F#REALITY',file=f)
PY
created=3
install -m 644 x-ui.service "$unit"
printf '\n[Service]\nUMask=0077\n' >> "$unit"
systemctl daemon-reload
systemctl enable --now x-ui.service
ready=0
for ((i=0;i<30;i++)); do
  if [[ $(ss -H -ltn "sport = :$web" | awk '{print $4}') == "127.0.0.1:$web" ]] &&
     ss -H -ltnp "sport = :$p" | grep -q xray &&
     curl -q --noproxy '*' -fsS --max-time 2 "http://127.0.0.1:$web/" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 1
done
(( ready )) || { journalctl -u x-ui -n 12 --no-pager || true; die "面板或 Xray 未就绪"; }
"$core" run -test -config bin/config.json
installed=1
echo "4/4 尝试启用内核自带 BBR"
modprobe tcp_bbr 2>/dev/null || true
modprobe sch_fq 2>/dev/null || true
if sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr &&
   sysctl -w net.core.default_qdisc=fq &&
   sysctl -w net.ipv4.tcp_congestion_control=bbr &&
   [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]] &&
   printf '%s\n' net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr > /etc/sysctl.d/99-xui-reality-bbr.conf; then
  echo "BBR 已启用，已写入启动配置"
else
  echo "BBR 未能完整启用或持久化，请检查内核支持及权限。面板和节点已安装。" >&2
fi
echo "安装完成。登录信息保存在 $info，请妥善保管。"
cat "$info"
