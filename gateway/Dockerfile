FROM debian:13-slim
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    nginx libnginx-mod-http-lua lua-resty-core libnginx-mod-http-modsecurity openssl python3 \
    && rm -rf /var/lib/apt/lists/*
COPY nginx.conf /etc/nginx/nginx.conf
COPY rules.conf guard.lua /etc/flowrun/
COPY pki.sh check.py /opt/flowrun/
RUN sed -i 's/\r$//' /opt/flowrun/pki.sh && nginx -V && dpkg-query -W nginx libnginx-mod-http-lua libmodsecurity3t64
USER 10101:10101
ENTRYPOINT ["nginx","-e","stderr","-g","daemon off;"]
