# Node.js API image for the Regional Health service.
# Pinned by digest (node:20-slim) so the build is reproducible and immune to
# a tag being repointed upstream.
FROM node:20-slim@sha256:2cf067cfed83d5ea958367df9f966191a942351a2df77d6f0193e162b5febfc0

# The seed script (run inside this container) needs the mysql CLI.
RUN apt-get update \
    && apt-get install -y --no-install-recommends default-mysql-client bash \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /usr/src/app

COPY package.json ./
RUN npm install --omit=dev

COPY . .

# The seed script lives in ../data-seed and is bind-mounted at runtime by
# docker-compose to /usr/local/bin/seed.sh (it is outside this build context,
# so it cannot be COPYed here).

# node:20-slim already ships a non-root "node" user (uid 1000) -- run as it
# instead of the image's root default.
USER node

EXPOSE 3000

CMD ["node", "server.js"]
