#!/bin/bash
# Cloud-init user-data, executed inside the Docker-backed EC2 instance
# container. Receives only the secret ARN and DB endpoint -- never the
# secret value (C3). On real EC2 this file is readable via IMDS by anything
# on the box; on LocalStack it sits in a world-readable file under
# /var/lib/cloud/instances/<id>/. Same discipline either way.
set -euo pipefail

cat >/etc/capacity-api.env <<ENV
PORT=${app_port}
DB_SECRET_ARN=${db_secret_arn}
AWS_REGION=${aws_region}
MYSQL_SSL_CA=/usr/src/app/aiven-ca.pem
%{ if aws_endpoint_url != "" }
AWS_ENDPOINT_URL=${aws_endpoint_url}
AWS_ACCESS_KEY_ID=test
AWS_SECRET_ACCESS_KEY=test
%{ endif }
ENV
chmod 600 /etc/capacity-api.env

# The Docker socket is mounted inside this instance (LocalStack shares the
# host daemon -- a `docker run` here creates a sibling of the instance, not a
# child of it; see FIDELITY.md). The app image was built + scanned by CI on
# that same shared daemon and tagged ${app_image_tag}, so it's already
# present locally -- no registry pull needed.
docker run -d \
  --name capacity-api \
  --restart unless-stopped \
  --env-file /etc/capacity-api.env \
  --memory=${app_memory_limit} \
  -p ${app_port}:${app_port} \
  ${app_image_tag}

apt-get update -y
apt-get install -y nginx

# `location /` gates on an internal auth_request subrequest to /readyz: when
# the app reports not-ready, nginx returns 503 WITHOUT ever proxying the
# request to the backend -- "a not-ready instance receives no traffic" (C4),
# provable by the app's own request metrics not moving while nginx 503s.
cat >/etc/nginx/sites-available/capacity-api <<NGINX
upstream capacity_api {
    server 127.0.0.1:${app_port};
}

server {
    listen 80;

    location = /_readyz_check {
        internal;
        proxy_pass http://capacity_api/readyz;
    }

    location /healthz {
        proxy_pass http://capacity_api/healthz;
    }

    location /readyz {
        proxy_pass http://capacity_api/readyz;
    }

    location / {
        auth_request /_readyz_check;
        error_page 500 = @not_ready;
        proxy_pass http://capacity_api;
    }

    location @not_ready {
        return 503 '{"ready":false,"reason":"UPSTREAM_NOT_READY"}';
        add_header Content-Type application/json always;
    }
}
NGINX

ln -sf /etc/nginx/sites-available/capacity-api /etc/nginx/sites-enabled/capacity-api
rm -f /etc/nginx/sites-enabled/default
systemctl restart nginx
