#!/usr/bin/env python3
"""link2xray.py ССЫЛКА ПОРТ – печатает конфиг клиента Xray с SOCKS на 127.0.0.1:ПОРТ.

Понимает ссылки, которые выдаёт vpnkit: vless:// (REALITY поверх TCP или XHTTP,
в том числе с шифрованием VLESS ML-KEM)
и hysteria2:// (TLS с закреплённым сертификатом и обфускацией salamander).
Используется только в тестах, чтобы пропустить настоящий трафик по каждой ссылке.
"""
import json
import sys
import urllib.parse as u

link, port = sys.argv[1], int(sys.argv[2])
p = u.urlparse(link)
q = dict(u.parse_qsl(p.query, keep_blank_values=True))

if p.scheme == "vless":
    reality = {"serverName": q["sni"], "publicKey": q["pbk"], "shortId": q.get("sid", ""),
               "fingerprint": q.get("fp", "chrome"), "spiderX": q.get("spx", "/")}
    stream = {"network": q.get("type", "tcp"), "security": "reality", "realitySettings": reality}
    if stream["network"] == "xhttp":
        stream["xhttpSettings"] = {"path": q.get("path", "/"), "mode": q.get("mode", "auto")}
    outbound = {"protocol": "vless", "settings": {"vnext": [{"address": p.hostname, "port": p.port,
                "users": [{"id": p.username, "encryption": q.get("encryption", "none"),
                "flow": q.get("flow", "")}]}]},
                "streamSettings": stream}
elif p.scheme == "hysteria2":
    tls = {"serverName": q.get("sni", p.hostname), "alpn": q.get("alpn", "h3").split(",")}
    if q.get("pinSHA256"):
        tls["pinnedPeerCertSha256"] = q["pinSHA256"]
    stream = {"network": "hysteria", "security": "tls", "tlsSettings": tls,
              "hysteriaSettings": {"version": 2, "auth": u.unquote(p.username)}}
    if q.get("obfs") == "salamander":
        stream["finalmask"] = {"udp": [{"type": "salamander", "settings": {"password": q["obfs-password"]}}]}
    outbound = {"protocol": "hysteria", "settings": {"version": 2, "address": p.hostname, "port": p.port},
                "streamSettings": stream}
else:
    sys.exit(f"неизвестная схема: {p.scheme}")

print(json.dumps({
    "log": {"loglevel": "warning"},
    "inbounds": [{"listen": "127.0.0.1", "port": port, "protocol": "socks", "settings": {"udp": False}}],
    "outbounds": [outbound],
}))
