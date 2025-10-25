#!usrbinenv bash
set -euo pipefail

# --------- editable defaults ----------
WG_INTERFACE=wg0
WG_PORT=51820
WG_NET=10.10.10.024
WG_SERVER_IP=10.10.10.124
CLIENT_IP=10.10.10.232
SSH_USER_DEFAULT=youruser
# -------------------------------------

# helper
echoinfo(){ echo -e n[INFO] $n; }

if [ $(id -u) -ne 0 ]; then
  echo Run as root or with sudo
  exit 1
fi

read -p ادخل اسم المستخدم الجديد (مثال hiba)  NEWUSER
if [ -z $NEWUSER ]; then NEWUSER=$SSH_USER_DEFAULT; fi

# Update & basic tools
apt update -y
apt upgrade -y
apt install -y curl wget ca-certificates gnupg lsb-release qrencode

# Create user
if ! id $NEWUSER devnull 2&1; then
  adduser --disabled-password --gecos  $NEWUSER
  usermod -aG sudo $NEWUSER
  echoinfo Created user $NEWUSER and added to sudoers.
fi

# Install and harden OpenSSH
apt install -y openssh-server
cp etcsshsshd_config etcsshsshd_config.bak  true

# disable root login and password auth (we'll still allow PasswordAuthentication temporarily for setup if needed)
sed -i 's^#PermitRootLogin.PermitRootLogin no' etcsshsshd_config  true
sed -i 's^PermitRootLogin.PermitRootLogin no' etcsshsshd_config  true
sed -i 's^#PasswordAuthentication.PasswordAuthentication no' etcsshsshd_config  true
sed -i 's^PasswordAuthentication.PasswordAuthentication no' etcsshsshd_config  true
# allow only the created user
if ! grep -q ^AllowUsers etcsshsshd_config; then
  echo AllowUsers $NEWUSER  etcsshsshd_config
else
  sed -i s^AllowUsers.AllowUsers $NEWUSER etcsshsshd_config
fi

systemctl restart sshd
echoinfo OpenSSH configured root login disabled, password auth disabled, only $NEWUSER allowed.

# WireGuard install
apt install -y wireguard qrencode

mkdir -p etcwireguard
chmod 700 etcwireguard
cd etcwireguard

# Generate server keys
umask 077
wg genkey  tee server_private.key  wg pubkey  server_public.key
SERVER_PRIV=$(cat server_private.key)
SERVER_PUB=$(cat server_public.key)

# Generate client keys
wg genkey  tee client_private.key  wg pubkey  client_public.key
CLIENT_PRIV=$(cat client_private.key)
CLIENT_PUB=$(cat client_public.key)

# Create wg config
cat  etcwireguard${WG_INTERFACE}.conf EOF
[Interface]
Address = ${WG_SERVER_IP}
ListenPort = ${WG_PORT}
PrivateKey = ${SERVER_PRIV}
SaveConfig = true
# PostUpPostDown to enable NAT
PostUp = sysctl -w net.ipv4.ip_forward=1
PostUp = iptables -t nat -A POSTROUTING -s ${WG_NET} -o eth0 -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -s ${WG_NET} -o eth0 -j MASQUERADE

# Clients appended below
EOF

# Append peer (client)
cat  etcwireguard${WG_INTERFACE}.conf EOF

[Peer]
PublicKey = ${CLIENT_PUB}
AllowedIPs = ${CLIENT_IP}
EOF

chmod 600 etcwireguard${WG_INTERFACE}.conf
systemctl enable wg-quick@${WG_INTERFACE}
systemctl start wg-quick@${WG_INTERFACE}

echoinfo WireGuard installed and started.

# Determine public IP
PUBLIC_IP=$(curl -s ifconfig.me  curl -s icanhazip.com  echo YOUR_SERVER_IP)

# Build client config file
CLIENT_CONF=rootwg-client.conf
cat  ${CLIENT_CONF} EOF
[Interface]
PrivateKey = ${CLIENT_PRIV}
Address = ${CLIENT_IP}
DNS = 1.1.1.1

[Peer]
PublicKey = ${SERVER_PUB}
Endpoint = ${PUBLIC_IP}${WG_PORT}
AllowedIPs = 0.0.0.00
PersistentKeepalive = 25
EOF

chmod 600 ${CLIENT_CONF}
echoinfo WireGuard client config saved to ${CLIENT_CONF}
echoinfo QR code for mobile (scan with WireGuard app)
qrencode -t ansiutf8  ${CLIENT_CONF}

# UFW firewall
apt install -y ufw
ufw default deny incoming
ufw default allow outgoing
ufw allow OpenSSH
ufw allow ${WG_PORT}udp
ufw allow 51820udp
# we will allow port 443 for sslh below
ufw allow 443tcp
ufw --force enable
echoinfo UFW configured allowed SSH, WireGuard UDP ${WG_PORT} and TCP 443.

# Install sslh (multiplexer) to allow SSH on 443
apt install -y sslh

# Configure sslh listen on 0.0.0.0443, forward SSH - 22, HTTPS - 8443 (if you run web server)
cat  etcdefaultsslh 'EOF'
# default file for sslh
RUN=yes
DAEMON=usrsbinsslh
DAEMON_OPTS=--user sslh --listen 0.0.0.0443 --ssh 127.0.0.122 --tls 127.0.0.18443 --anyprot 127.0.0.14444
EOF

systemctl enable sslh
systemctl restart sslh
echoinfo sslh installed and running on port 443. It will forward SSH to port 22 (so SSH works even if 22 is blocked).

# Install websocat (get latest release from GitHub)
echoinfo Downloading latest websocat binary...
ARCH=linux-amd64
# fetch latest release download URL (this relies on GitHub availability)
WS_TEMP=usrlocalbinwebsocat
LATEST_URL=$(curl -s httpsapi.github.comreposviwebsocatreleaseslatest 
   grep browser_download_url  grep linux  grep amd64  head -n1  cut -d '' -f4  true)

if [ -n $LATEST_URL ]; then
  wget -q -O ${WS_TEMP} $LATEST_URL  true
fi
if [ ! -f ${WS_TEMP} ]; then
  echoinfo fallback trying prebuilt name
  wget -q -O ${WS_TEMP} httpsgithub.comviwebsocatreleasesdownloadv1.8.0websocat-linux-amd64  true
fi
chmod +x ${WS_TEMP}  true

if ! command -v websocat devnull 2&1; then
  echoinfo websocat download may have failed. Please check manually. Continuing.
fi

# Systemd service for websocat listen on localhost8000 (ws) - tcp 127.0.0.122
cat  etcsystemdsystemwebsocat.service 'EOF'
[Unit]
Description=websocat ws-tcp bridge (LOCAL ONLY)
After=network.target

[Service]
ExecStart=usrlocalbinwebsocat -b -s 127.0.0.18000 tcp127.0.0.122
Restart=always
User=root

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable websocat
systemctl start websocat  true
echoinfo websocat service created (listening ws on 127.0.0.18000 and forwarding to ssh 127.0.0.122).

# Final instructions printed to user
cat EOF

✅ Setup finished!

What was installed & how to use

1) WireGuard VPN
   - Server config etcwireguard${WG_INTERFACE}.conf
   - Client config ${CLIENT_CONF}
   - Scan the QR code above with WireGuard mobile app or copy the file to client.
   - To manage sudo systemctl startstopstatus wg-quick@${WG_INTERFACE}

2) SSH access
   - Use the user ${NEWUSER}
   - SSH normal port 22
   - Also SSH available on port 443 thanks to sslh (useful if 22 blocked)
     Example ssh -p 443 ${NEWUSER}@${PUBLIC_IP}

3) SSH over WebSocket (prepared)
   - websocat is running on 127.0.0.18000 and forwards ws - ssh.
   - To use WSS from outside you need a TLS-terminating reverse-proxy (CaddyNginx) that proxies wssyourserver - ws127.0.0.18000
   - Example Caddyfile (if you have a domain and want automatic TLS)
     ----------------------------------------------------------------
     your.domain.tld {
       reverse_proxy ssh 127.0.0.18000 {
         header_up Host {host}
         header_up X-Real-IP_
