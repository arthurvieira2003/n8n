#!/usr/bin/env bash
# Atualiza o n8n de produção (stack "n8n-copapel" do Portainer) de 2.36.9 para 3.5.5.
#
# Rode no host Docker de produção, numa sessão SSH interativa (ssh -t):
#   ./upgrade-prd-3.5.5.sh preflight         checagens e pull das imagens, sem downtime (rode antes)
#   ./upgrade-prd-3.5.5.sh                   atualização completa, com pausa para o passo do Portainer
#   ./upgrade-prd-3.5.5.sh rollback <DIR>    volta para 2.36.9 a partir do backup em <DIR>
#
# Tudo fica registrado em <DIR>/upgrade.log.
set -Eeuo pipefail

NEW_IMAGE=copapel/n8n:3.5.5
NEW_RUNNERS_IMAGE=n8nio/runners:3.5.5
OLD_IMAGE=copapel/n8n:2.36.9-compat
VOLUME=n8n_n8n_data
MAIN=n8n
WORKERS=(n8n-worker-1 n8n-worker-2)
RUNNERS=(n8n-task-runners-1 n8n-task-runners-2)
STOP_TIMEOUT=120 # segundos para os workers terminarem as execuções em andamento
READY_TIMEOUT=1200 # as migrations 2.x -> 3.x podem demorar
NEW_STACK_URL=https://github.com/arthurvieira2003/n8n/blob/homolog/stable-3.5.5/docker-compose.prod.yml
DB_DUMP=n8n-2.36.9.dump
VOLUME_TAR=n8n_data-2.36.9.tgz
OLD_STACK=stack-2.36.9.yml

# ---------------------------------------------------------------- utilitários
if [[ -t 1 ]]; then R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' B=$'\e[1;36m' N=$'\e[0m'; else R='' G='' Y='' B='' N=''; fi
step() { echo; echo "${B}==> $*${N}"; }
ok() { echo "${G}  ✔ $*${N}"; }
warn() { echo "${Y}  ! $*${N}"; }
die() { echo "${R}  ✘ $*${N}" >&2; exit 1; }
trap 'echo "${R}  ✘ Falha na linha $LINENO. Nada foi feito depois deste ponto.${N}" >&2' ERR

pause() {
	echo
	echo "${Y}$*${N}"
	read -r -n1 -s -p "${B}Pressione qualquer tecla para continuar...${N}" </dev/tty
	echo
}

confirm() {
	local answer
	read -r -p "${Y}$* Digite SIM para continuar: ${N}" answer </dev/tty
	[[ "$answer" == "SIM" ]] || die "Cancelado."
}

app_containers() { echo "$MAIN" "${WORKERS[@]}" "${RUNNERS[@]}"; }
image_of() { docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null || echo "?"; }
state_of() { docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null || echo "missing"; }
health_of() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$1" 2>/dev/null || echo "missing"; }

# Lê as credenciais do banco da própria container n8n, para não digitar senha.
load_db() {
	[[ -n "${DB_HOST:-}" ]] && return
	local env
	env=$(docker inspect "$MAIN" --format '{{range .Config.Env}}{{println .}}{{end}}')
	DB_HOST=$(sed -n 's/^DB_POSTGRESDB_HOST=//p' <<<"$env")
	DB_PORT=$(sed -n 's/^DB_POSTGRESDB_PORT=//p' <<<"$env")
	DB_NAME=$(sed -n 's/^DB_POSTGRESDB_DATABASE=//p' <<<"$env")
	DB_USER=$(sed -n 's/^DB_POSTGRESDB_USER=//p' <<<"$env")
	PGPASSWORD=$(sed -n 's/^DB_POSTGRESDB_PASSWORD=//p' <<<"$env")
	export PGPASSWORD
	[[ -n "$DB_HOST" && -n "$DB_NAME" && -n "$DB_USER" ]] || die "Não achei as variáveis DB_POSTGRESDB_* na container $MAIN."
}

# Cliente Postgres numa container; a senha vai por variável de ambiente, nunca na linha de comando.
pg() {
	docker run --rm -i --network host -e PGPASSWORD -e HOME=/tmp \
		--user "$(id -u):$(id -g)" -v "$BACKUP_DIR":/backup -w /backup \
		"${PG_IMAGE:-postgres:18-alpine}" "$@"
}
psql_db() { pg psql -h "$DB_HOST" -p "${DB_PORT:-5432}" -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -tA "$@"; }

# pg_dump/pg_restore da mesma versão major do servidor evitam incompatibilidades.
pick_pg_image() {
	local num
	num=$(psql_db -c 'show server_version_num' | tr -d '[:space:]')
	[[ "$num" =~ ^[0-9]+$ ]] || die "Não consegui ler a versão do Postgres em $DB_HOST:$DB_PORT."
	PG_IMAGE="postgres:$((num / 10000))-alpine"
	ok "Postgres $DB_HOST:$DB_PORT banco '$DB_NAME' versão $((num / 10000)) (cliente $PG_IMAGE)"
}

wait_ready() {
	local expected_image=$1 waited=0 last_restarts restarts
	step "Aguardando o n8n principal ficar pronto (até $((READY_TIMEOUT / 60)) min; migrations rodam agora)"
	[[ "$(image_of "$MAIN")" == "$expected_image" ]] || die "A container $MAIN usa $(image_of "$MAIN"), esperado $expected_image."
	last_restarts=$(docker inspect -f '{{.RestartCount}}' "$MAIN")
	until docker exec "$MAIN" node -e "fetch('http://localhost:5678/healthz/readiness').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" >/dev/null 2>&1; do
		restarts=$(docker inspect -f '{{.RestartCount}}' "$MAIN" 2>/dev/null || echo 0)
		if ((restarts > last_restarts + 2)); then
			docker logs --tail 40 "$MAIN" 2>&1 || true
			die "A container $MAIN está reiniciando em loop. Veja o log acima. Se for o caso, rode o rollback."
		fi
		((waited >= READY_TIMEOUT)) && { docker logs --tail 40 "$MAIN" 2>&1 || true; die "O n8n não ficou pronto em $((READY_TIMEOUT / 60)) min."; }
		printf '  [%4ss] %s\n' "$waited" "$(docker logs --tail 1 "$MAIN" 2>&1 | cut -c1-150)"
		sleep 10
		waited=$((waited + 10))
	done
	ok "n8n principal pronto ($(image_of "$MAIN"))"

	local c
	for c in "${WORKERS[@]}"; do
		waited=0
		until [[ "$(health_of "$c")" == "healthy" ]]; do
			((waited >= 300)) && { docker logs --tail 30 "$c" 2>&1 || true; die "$c não ficou healthy em 5 min."; }
			sleep 10
			waited=$((waited + 10))
		done
		ok "$c healthy ($(image_of "$c"))"
	done
	sleep 15 # dá tempo dos runners se registrarem nos workers
	for c in "${RUNNERS[@]}"; do
		[[ "$(state_of "$c")" == "running" ]] || { docker logs --tail 30 "$c" 2>&1 || true; die "$c não está rodando."; }
		ok "$c rodando ($(image_of "$c"))"
	done
}

# ---------------------------------------------------------------- etapas
preflight() {
	step "Checagens iniciais"
	docker info >/dev/null 2>&1 || die "Sem acesso ao Docker. Rode com um usuário do grupo docker ou com sudo."
	local c
	for c in $(app_containers); do
		[[ "$(state_of "$c")" != "missing" ]] || die "Container $c não existe neste host. É o host de produção?"
	done
	ok "Containers da stack encontradas"
	docker volume inspect "$VOLUME" >/dev/null 2>&1 || die "Volume $VOLUME não existe."
	ok "Volume $VOLUME encontrado"
	local current
	current=$(image_of "$MAIN")
	if [[ "$current" == "$OLD_IMAGE" ]]; then ok "Versão atual: $current"; else warn "Versão atual é $current (esperado $OLD_IMAGE)."; fi

	load_db
	pick_pg_image

	local db_mb vol_mb free_mb
	db_mb=$(psql_db -c 'select pg_database_size(current_database())/1024/1024' | tr -d '[:space:]')
	vol_mb=$(docker run --rm -v "$VOLUME":/data:ro alpine du -sm /data | cut -f1)
	free_mb=$(df -Pm "$BACKUP_DIR" | awk 'NR==2 {print $4}')
	ok "Banco: ${db_mb} MB | volume: ${vol_mb} MB | livre em $BACKUP_DIR: ${free_mb} MB"
	((free_mb > (db_mb + vol_mb) * 2)) || die "Pouco espaço livre para o backup."

	step "Baixando as imagens novas (não afeta o que está rodando)"
	docker pull "$NEW_IMAGE"
	docker pull "$NEW_RUNNERS_IMAGE"
	docker pull "$PG_IMAGE" >/dev/null
	docker pull alpine >/dev/null
	ok "Imagens prontas"
}

stop_app() {
	step "Parando o n8n (o Redis continua no ar)"
	docker stop -t "$STOP_TIMEOUT" "$MAIN" >/dev/null
	ok "$MAIN parado"
	echo "  Workers terminando as execuções em andamento (até ${STOP_TIMEOUT}s)..."
	docker stop -t "$STOP_TIMEOUT" "${WORKERS[@]}" >/dev/null
	ok "Workers parados"
	docker stop "${RUNNERS[@]}" >/dev/null
	ok "Runners parados"
	local c
	for c in $(app_containers); do
		[[ "$(state_of "$c")" != "running" ]] || die "$c ainda está rodando."
	done
}

backup_db() {
	step "Backup do banco"
	pg pg_dump -h "$DB_HOST" -p "${DB_PORT:-5432}" -U "$DB_USER" -d "$DB_NAME" -Fc -f "/backup/$DB_DUMP"
	local toc
	toc=$(pg pg_restore -l "/backup/$DB_DUMP")
	grep -q ' TABLE DATA public workflow_entity ' <<<"$toc" || die "O dump não tem a tabela workflow_entity."
	ok "$BACKUP_DIR/$DB_DUMP ($(du -h "$BACKUP_DIR/$DB_DUMP" | cut -f1), $(grep -c ' TABLE DATA ' <<<"$toc") tabelas)"
}

backup_volume() {
	step "Backup do volume $VOLUME (contém a chave de criptografia)"
	docker run --rm -v "$VOLUME":/data:ro -v "$BACKUP_DIR":/backup alpine tar czf "/backup/$VOLUME_TAR" -C /data .
	local files
	files=$(docker run --rm -v "$BACKUP_DIR":/backup:ro alpine tar tzf "/backup/$VOLUME_TAR")
	grep -qx './config' <<<"$files" || die "O backup do volume não tem o arquivo config."
	ok "$BACKUP_DIR/$VOLUME_TAR ($(du -h "$BACKUP_DIR/$VOLUME_TAR" | cut -f1))"
}

restore_db() {
	step "Restaurando o banco a partir de $DB_DUMP"
	# Remove as tabelas criadas pela 3.x; o restore recria as da 2.36.9.
	psql_db <<'SQL'
DO $$
DECLARE r record;
BEGIN
	FOR r IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' LOOP
		EXECUTE format('DROP TABLE IF EXISTS public.%I CASCADE', r.tablename);
	END LOOP;
	FOR r IN SELECT sequence_name FROM information_schema.sequences WHERE sequence_schema = 'public' LOOP
		EXECUTE format('DROP SEQUENCE IF EXISTS public.%I CASCADE', r.sequence_name);
	END LOOP;
END $$;
SQL
	pg pg_restore -h "$DB_HOST" -p "${DB_PORT:-5432}" -U "$DB_USER" -d "$DB_NAME" \
		--clean --if-exists --no-owner --single-transaction --exit-on-error "/backup/$DB_DUMP"
	ok "Banco restaurado ($(psql_db -c 'select count(*) from workflow_entity' | tr -d '[:space:]') workflows)"
}

restore_volume() {
	step "Restaurando o volume $VOLUME"
	docker run --rm -v "$VOLUME":/data -v "$BACKUP_DIR":/backup:ro alpine \
		sh -c "find /data -mindepth 1 -delete && tar xzf /backup/$VOLUME_TAR -C /data"
	ok "Volume restaurado"
}

write_old_stack() {
	cat >"$BACKUP_DIR/$OLD_STACK" <<'YAML'
services:
  redis-n8n:
    image: redis:7-alpine
    container_name: redis-n8n
    restart: always
    # Teto de memória (28/10/2026): pico medido com folga.
    mem_limit: 256m
    memswap_limit: 256m
    command: ["redis-server", "--save", "300 1", "--appendonly", "no", "--stop-writes-on-bgsave-error", "no", "--maxmemory", "512mb", "--maxmemory-policy", "noeviction"]
    volumes:
      - redis_n8n_data:/data
    logging:
      driver: json-file
      options:
        max-size: "20m"
        max-file: "3"
    networks:
      - default
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 10s

  n8n:
    image: copapel/n8n:2.36.9-compat
    container_name: n8n
    restart: always
    # Teto de memória (28/10/2026): pico medido com folga.
    mem_limit: 1536m
    memswap_limit: 1536m
    ports:
      - "5678:5678"
    volumes:
      - n8n_data:/home/node/.n8n
    logging:
      driver: json-file
      options:
        max-size: "20m"
        max-file: "3"
    networks:
      - default
    depends_on:
      - redis-n8n
    environment:
      N8N_PROTOCOL: https
      N8N_HOST: n8n.copapel.com.br
      N8N_PROXY_HOPS: "1"
      NODE_ENV: production
      N8N_LICENSE_UNLOCK_ALL: "true"
      WEBHOOK_URL: https://n8n.copapel.com.br/
      GENERIC_TIMEZONE: America/Sao_Paulo
      TZ: America/Sao_Paulo
      N8N_RELEASE_TYPE: stable
      DB_TYPE: postgresdb
      DB_POSTGRESDB_HOST: 172.16.10.2
      DB_POSTGRESDB_PORT: "5433"
      DB_POSTGRESDB_DATABASE: ${POSTGRES_DB}
      DB_POSTGRESDB_USER: ${POSTGRES_USER}
      DB_POSTGRESDB_PASSWORD: ${POSTGRES_PASSWORD}
      EXECUTIONS_MODE: queue
      QUEUE_BULL_REDIS_HOST: redis-n8n
      QUEUE_BULL_REDIS_PORT: "6379"
      QUEUE_HEALTH_CHECK_ACTIVE: "true"
      OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS: "true"
      EXECUTIONS_DATA_SAVE_ON_SUCCESS: all
      EXECUTIONS_DATA_SAVE_ON_ERROR: all
      EXECUTIONS_DATA_SAVE_ON_PROGRESS: "false"
      EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS: "true"
      EXECUTIONS_DATA_PRUNE: "true"
      EXECUTIONS_DATA_MAX_AGE: "168"
      EXECUTIONS_DATA_PRUNE_MAX_COUNT: "350000"
      NODES_EXCLUDE: ""

  n8n-worker-1:
    image: copapel/n8n:2.36.9-compat
    container_name: n8n-worker-1
    restart: always
    # Teto de memória (28/10/2026): pico medido com folga.
    mem_limit: 1280m
    memswap_limit: 1280m
    command: worker
    logging:
      driver: json-file
      options:
        max-size: "20m"
        max-file: "3"
    volumes:
      - n8n_data:/home/node/.n8n
    networks:
      - default
    depends_on:
      - n8n
      - redis-n8n
    healthcheck:
      test: ["CMD", "node", "-e", "fetch('http://localhost:5678/healthz/readiness').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"]
      interval: 30s
      timeout: 5s
      retries: 3
    environment:
      N8N_PROTOCOL: https
      N8N_HOST: n8n.copapel.com.br
      N8N_PROXY_HOPS: "1"
      NODE_ENV: production
      N8N_LICENSE_UNLOCK_ALL: "true"
      WEBHOOK_URL: https://n8n.copapel.com.br/
      GENERIC_TIMEZONE: America/Sao_Paulo
      TZ: America/Sao_Paulo
      N8N_RELEASE_TYPE: stable
      DB_TYPE: postgresdb
      DB_POSTGRESDB_HOST: 172.16.10.2
      DB_POSTGRESDB_PORT: "5433"
      DB_POSTGRESDB_DATABASE: ${POSTGRES_DB}
      DB_POSTGRESDB_USER: ${POSTGRES_USER}
      DB_POSTGRESDB_PASSWORD: ${POSTGRES_PASSWORD}
      EXECUTIONS_MODE: queue
      QUEUE_BULL_REDIS_HOST: redis-n8n
      QUEUE_BULL_REDIS_PORT: "6379"
      QUEUE_HEALTH_CHECK_ACTIVE: "true"
      OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS: "true"
      EXECUTIONS_DATA_SAVE_ON_SUCCESS: all
      EXECUTIONS_DATA_SAVE_ON_ERROR: all
      EXECUTIONS_DATA_SAVE_ON_PROGRESS: "false"
      EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS: "true"
      EXECUTIONS_DATA_PRUNE: "true"
      EXECUTIONS_DATA_MAX_AGE: "168"
      EXECUTIONS_DATA_PRUNE_MAX_COUNT: "350000"
      QUEUE_WORKER_CONCURRENCY: "10"
      N8N_RUNNERS_MODE: external
      N8N_RUNNERS_AUTH_TOKEN: ${N8N_RUNNERS_AUTH_TOKEN}
      N8N_RUNNERS_BROKER_LISTEN_ADDRESS: 0.0.0.0
      N8N_RUNNERS_TASK_REQUEST_TIMEOUT: "60"

  n8n-worker-2:
    image: copapel/n8n:2.36.9-compat
    container_name: n8n-worker-2
    restart: always
    # Teto de memória (28/10/2026): pico medido com folga.
    mem_limit: 1280m
    memswap_limit: 1280m
    command: worker
    logging:
      driver: json-file
      options:
        max-size: "20m"
        max-file: "3"
    volumes:
      - n8n_data:/home/node/.n8n
    networks:
      - default
    depends_on:
      - n8n
      - redis-n8n
    healthcheck:
      test: ["CMD", "node", "-e", "fetch('http://localhost:5678/healthz/readiness').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"]
      interval: 30s
      timeout: 5s
      retries: 3
    environment:
      N8N_PROTOCOL: https
      N8N_HOST: n8n.copapel.com.br
      N8N_PROXY_HOPS: "1"
      NODE_ENV: production
      N8N_LICENSE_UNLOCK_ALL: "true"
      WEBHOOK_URL: https://n8n.copapel.com.br/
      GENERIC_TIMEZONE: America/Sao_Paulo
      TZ: America/Sao_Paulo
      N8N_RELEASE_TYPE: stable
      DB_TYPE: postgresdb
      DB_POSTGRESDB_HOST: 172.16.10.2
      DB_POSTGRESDB_PORT: "5433"
      DB_POSTGRESDB_DATABASE: ${POSTGRES_DB}
      DB_POSTGRESDB_USER: ${POSTGRES_USER}
      DB_POSTGRESDB_PASSWORD: ${POSTGRES_PASSWORD}
      EXECUTIONS_MODE: queue
      QUEUE_BULL_REDIS_HOST: redis-n8n
      QUEUE_BULL_REDIS_PORT: "6379"
      QUEUE_HEALTH_CHECK_ACTIVE: "true"
      OFFLOAD_MANUAL_EXECUTIONS_TO_WORKERS: "true"
      EXECUTIONS_DATA_SAVE_ON_SUCCESS: all
      EXECUTIONS_DATA_SAVE_ON_ERROR: all
      EXECUTIONS_DATA_SAVE_ON_PROGRESS: "false"
      EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS: "true"
      EXECUTIONS_DATA_PRUNE: "true"
      EXECUTIONS_DATA_MAX_AGE: "168"
      EXECUTIONS_DATA_PRUNE_MAX_COUNT: "350000"
      QUEUE_WORKER_CONCURRENCY: "10"
      N8N_RUNNERS_MODE: external
      N8N_RUNNERS_AUTH_TOKEN: ${N8N_RUNNERS_AUTH_TOKEN}
      N8N_RUNNERS_BROKER_LISTEN_ADDRESS: 0.0.0.0
      N8N_RUNNERS_TASK_REQUEST_TIMEOUT: "60"

  task-runners-1:
    image: n8nio/runners:2.36.9
    container_name: n8n-task-runners-1
    restart: always
    # Teto de memória (28/10/2026): pico medido com folga.
    mem_limit: 512m
    memswap_limit: 512m
    logging:
      driver: json-file
      options:
        max-size: "20m"
        max-file: "3"
    networks:
      - default
    depends_on:
      - n8n-worker-1
    environment:
      N8N_RUNNERS_AUTH_TOKEN: ${N8N_RUNNERS_AUTH_TOKEN}
      N8N_RUNNERS_MAX_CONCURRENCY: "10"
      N8N_RUNNERS_AUTO_SHUTDOWN_TIMEOUT: "0"
      TZ: America/Sao_Paulo
      GENERIC_TIMEZONE: America/Sao_Paulo
      N8N_RUNNERS_TASK_BROKER_URI: http://n8n-worker-1:5679

  task-runners-2:
    image: n8nio/runners:2.36.9
    container_name: n8n-task-runners-2
    restart: always
    # Teto de memória (28/10/2026): pico medido com folga.
    mem_limit: 512m
    memswap_limit: 512m
    logging:
      driver: json-file
      options:
        max-size: "20m"
        max-file: "3"
    networks:
      - default
    depends_on:
      - n8n-worker-2
    environment:
      N8N_RUNNERS_AUTH_TOKEN: ${N8N_RUNNERS_AUTH_TOKEN}
      N8N_RUNNERS_MAX_CONCURRENCY: "10"
      N8N_RUNNERS_AUTO_SHUTDOWN_TIMEOUT: "0"
      TZ: America/Sao_Paulo
      GENERIC_TIMEZONE: America/Sao_Paulo
      N8N_RUNNERS_TASK_BROKER_URI: http://n8n-worker-2:5679

volumes:
  n8n_data:
    external: true
    name: n8n_n8n_data
  redis_n8n_data: {}

networks:
  default:
    external: true
    name: n8n_default
YAML
}

# ---------------------------------------------------------------- fluxos
upgrade() {
	BACKUP_DIR="$HOME/backup-n8n-$(date +%Y%m%d-%H%M)"
	mkdir -p "$BACKUP_DIR"
	exec > >(tee -a "$BACKUP_DIR/upgrade.log") 2>&1
	echo "Backup e log em: $BACKUP_DIR"

	preflight
	write_old_stack
	ok "Stack antiga salva em $BACKUP_DIR/$OLD_STACK (para rollback)"

	echo
	confirm "A partir daqui o n8n de produção fica FORA DO AR até o fim do script."
	stop_app
	backup_db
	backup_volume

	pause "AGORA NO PORTAINER (produção):
  1. Stacks → n8n-copapel → aba Editor.
  2. Apague todo o conteúdo e cole o docker-compose.prod.yml da branch homolog/stable-3.5.5:
     $NEW_STACK_URL
     (no seu VS Code: arquivo docker-compose.prod.yml na raiz do repositório)
  3. Não mexa nas variáveis de ambiente da stack.
  4. Clique em 'Update the stack', ligue 'Re-pull image and redeploy' e confirme.
  5. Espere o Portainer terminar o deploy e volte aqui."

	wait_ready "$NEW_IMAGE"

	step "Diretório de storage"
	docker exec "$MAIN" ls -1 /home/node/.n8n | sed 's/^/  /'
	if docker exec "$MAIN" test -d /home/node/.n8n/binaryData; then warn "binaryData ainda existe; confira o log do n8n."; else ok "binaryData renomeado para storage"; fi

	step "Concluído: n8n $(docker exec "$MAIN" n8n --version 2>/dev/null || echo '?') no ar"
	cat <<EOF
  Valide agora no navegador (https://n8n.copapel.com.br):
    - login e Settings → Usage/licença (plano Enterprise);
    - um workflow com webhook, um com Code node e um do SAP;
    - Settings → relatório de migração (v3);
    - na próxima hora, execuções com falha na lista de Executions.

  Se precisar voltar para a 2.36.9:
    $0 rollback $BACKUP_DIR
EOF
}

rollback() {
	BACKUP_DIR=${1:-}
	[[ -n "$BACKUP_DIR" && -d "$BACKUP_DIR" ]] || die "Uso: $0 rollback <diretório do backup>"
	BACKUP_DIR=$(cd "$BACKUP_DIR" && pwd)
	local f
	for f in "$DB_DUMP" "$VOLUME_TAR" "$OLD_STACK"; do
		[[ -s "$BACKUP_DIR/$f" ]] || die "Falta $BACKUP_DIR/$f."
	done
	exec > >(tee -a "$BACKUP_DIR/upgrade.log") 2>&1
	step "ROLLBACK para 2.36.9 a partir de $BACKUP_DIR"

	load_db
	pick_pg_image
	confirm "O banco e o volume voltam ao estado do backup. Tudo que rodou na 3.5.5 depois disso se perde."
	stop_app
	restore_db
	restore_volume

	pause "AGORA NO PORTAINER (produção):
  1. Stacks → n8n-copapel → aba Editor.
  2. Apague todo o conteúdo e cole a stack antiga. Para vê-la, rode em outro terminal:
       cat $BACKUP_DIR/$OLD_STACK
  3. Não mexa nas variáveis de ambiente da stack.
  4. Clique em 'Update the stack' e confirme.
  5. Espere o Portainer terminar o deploy e volte aqui."

	wait_ready "$OLD_IMAGE"
	step "Rollback concluído: produção de volta na 2.36.9"
}

main() {
	case "${1:-}" in
	"") upgrade ;;
	preflight)
		BACKUP_DIR=$(mktemp -d -p "$HOME")
		preflight
		rmdir "$BACKUP_DIR"
		step "Preflight OK. Ao meio-dia, rode: $0"
		;;
	rollback) rollback "${2:-}" ;;
	*) die "Uso: $0 [preflight | rollback <diretório do backup>]" ;;
	esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
