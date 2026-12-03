# Backend hand-over

What the infrastructure gives the backend, and what the app can expect from it. Values below are for the `local` plan (domain
`cryfio.test`); other plans change only the host names and the certificate authority. Everything marked **verified** was run
against the cluster on 2026-11-28 (setup-log step 148 to 152); **not built** means it is a proposal the team has to approve.

## 1. Environment variables

They sit in the Secret `backend-env` of namespace `cryfio-app`, created by `make cluster` from the encrypted secrets and the
database's generated password. In the backend's Deployment use `envFrom: [{secretRef: {name: backend-env}}]`.

| Variable | Value (local plan) | Use |
|---|---|---|
| `SPRING_PROFILES_ACTIVE` | `dev` | the only runnable profile today: email codes appear in the log, test data only |
| `DB_HOST`, `DB_HOST_PORT`, `DB_NAME` | `cryfio-db-rw.cryfio-data.svc.cluster.local`, `5432`, `cryfio` | PostgreSQL (metadata, key envelopes, audit log) |
| `DB_USERNAME`, `DB_PASSWORD` | user `cryfio`, generated | application login, owner of database `cryfio` |
| `REDIS_HOST`, `REDIS_PORT`, `SPRING_DATA_REDIS_PASSWORD` | `redis.cryfio-data.svc.cluster.local`, `6379` | registration tokens, login challenges, sessions |
| `GARAGE_ENDPOINT` | `http://garage.cryfio-data.svc.cluster.local:3900` | the backend's own S3 calls, inside the cluster |
| `GARAGE_PRESIGNER_ENDPOINT` | `https://s3.cryfio.test`; `private_site.backend.s3_public_endpoint` overrides it (USB test: `http://localhost:3900`) | host to put into **pre-signed URLs** (see 3) |
| `GARAGE_REGION` | `garage` | signing region (any other value is refused with HTTP 400) |
| `GARAGE_BUCKET` | `om-cryfio-files` | the only bucket the backend key can use |
| `GARAGE_ACCESS_KEY`, `GARAGE_SECRET_KEY` | Garage key `cryfio-backend` | read and write on the bucket |
| `AUTH_JWT_SECRET` | from the encrypted secrets (Base64URL, 32 bytes) | signs the bearer tokens |
| `AUTH_FAKE_SALT_SECRET` | from the encrypted secrets | used by the login |

Verified: login to the database with these credentials from a pod of `cryfio-app`; PUT, GET and DELETE of an object with the key.
The cloud-site bucket is not reachable with this key and the backend never needs it.

## 2. Where it runs and how it is reached

- Inside the cluster: Deployment `backend` in `cryfio-app`, Service `backend` port **8080**, probes `GET /actuator/health` returning 200.
  The image is set by `private_site.backend.image` and `tag` in the plan (chart `private-site/charts/backend`); empty means
  a stub. Images should come from a registry that is **not chosen yet** (it will need a pull secret); until then an image
  can be imported into k3s by hand and named in the real profile (`profiles/local.yaml`, git-ignored).
- From outside: `https://api.cryfio.test` through Traefik (certificate from the cluster's own authority). Verified with the
  real backend on 2026-12-02 (`/actuator/health` UP).
- The network policy lets `cryfio-app` reach PostgreSQL (5432) and Garage (3900) and lets Traefik reach the backend (8080).
  A **new pod is refused by the database for a few seconds** (up to about 10 s measured) until the network-policy controller learns its
  address, so the backend must retry its first database connection (Hikari does by default; do not exit on the first failure).
- Developing on your own machine against the cluster: `kubectl -n cryfio-data port-forward svc/cryfio-db-rw 5432` (use
  `localhost` in the URL and the same user and password), and either `port-forward svc/garage 3900` or add
  `192.168.56.10 api.cryfio.test s3.cryfio.test` to your hosts file and trust the CA:
  `kubectl -n cert-manager get secret cryfio-local-ca -o jsonpath='{.data.ca\.crt}'` (base64-decoded). A Compose stack for
  working without a cluster (`dev/compose.dev.yaml`) is not written yet.

## 3. Object storage and pre-signed URLs (what the app expects)

- **Path-style** addressing (`https://s3.cryfio.test/om-cryfio-files/<key>`), Signature V4, region `garage`, service `s3`.
- A pre-signed URL is only valid for the host it was signed for. Sign it with `GARAGE_PRESIGNER_ENDPOINT` (what the phone can reach), not
  with `GARAGE_ENDPOINT`. Verified: a PUT and a GET pre-signed for `s3.cryfio.test` worked through Traefik (HTTP 200), and the same URL
  with a changed signature was refused (403).
- Multipart parts of 16 MiB (AR-20): supported by Garage; **not yet tested** through the ingress. Garage has no versioning and
  no server-side encryption (files are already encrypted on the phone), and no lifecycle for abandoned multipart uploads is set
  yet, so the backend's orphan-upload CronJob must abort them (`AbortMultipartUpload`).
- Garage allows only the backend key and the read-only sync key on the bucket. Deleting an object is final: the cloud copy follows
  within 30 minutes (the sync mirrors deletions).
- If a tunnel service ever replaces port forwarding, its request-body limit (100 MB on the free plans) applies to the app.

## 4. Admin API for Dolibarr (AD-06) — not built

Proposed, for the team to approve: a second listener on port **8443**, mutual TLS, reachable only from `cryfio-admin`. The
infrastructure side would add: a client certificate for Dolibarr and a server certificate for the backend, both issued by
`cryfio-issuer` and mounted at `/etc/cryfio/mtls/{tls.crt,tls.key,ca.crt}`, and a NetworkPolicy allowing `cryfio-admin` to
`cryfio-app:8443`. Until then no policy allows that path, so it is closed.

## 5. Also good to know

- One backend replica today (not fixed by the SRS); PostgreSQL is one instance with 1 GiB of memory, sized for development.
- Backend logs go to stdout; Prometheus does not scrape the backend yet. If it exposes `/actuator/prometheus` on 8080, tell the
  infrastructure side and a ServiceMonitor will be added.
- Outgoing traffic from pods is not restricted. Mail (SES, IF-09) is not wired: the self-hosted cloud site has no equivalent.

Done check for this page: run the backend with section 1 and 2 against the cluster, log in, upload an object through a
pre-signed URL and read it back.
