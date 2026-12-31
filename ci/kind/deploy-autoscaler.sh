#!/usr/bin/env bash
# Usage: deploy-autoscaler.sh <release tarball>
# Deploys app-autoscaler with a BOSH director in Docker and connects it to the CF of kind-deployment.
# Needs a running kind-deployment (KIND_DEPLOYMENT_PATH), a director created with docker/create-env
# (DIRECTOR_PATH), UAA_ADMIN_SECRET and SERVICE_BROKER_PASSWORD.
# Runs once per environment. Recreate kind and the director before running it again.
set -euo pipefail

release_tarball="$(realpath "$1")"
readonly release_tarball
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

readonly system_domain="cf.127-0-0-1.nip.io"
readonly bosh_network="bosh-net"
# The cloud config of docker/create-env reserves 10.245.0.2-10.245.0.10, the director uses .10.
# The proxy gets .5 and the kind nodes .6 to .9, docker refuses to connect a fifth node.
readonly cf_proxy_ip="10.245.0.5"
readonly certs="${KIND_DEPLOYMENT_PATH}/temp/certs"
readonly client_id="autoscaler_client_id"
client_secret="$(openssl rand -hex 16)"
work_dir="$(mktemp -d)"
readonly client_secret work_dir

step() { echo; echo "===> $*"; }

connect_networks() {
	step "Connecting the kind nodes to the BOSH network"
	# The CF router needs a direct route to the autoscaler VMs
	local index=6 node
	for node in $(docker ps --filter label=io.x-k8s.kind.cluster=cfk8s --format '{{.Names}}'); do
		docker network connect --ip "10.245.0.${index}" "${bosh_network}" "${node}"
		index=$((index + 1))
	done

	step "Forwarding CF router, NATS and log-cache to ${cf_proxy_ip}"
	kubectl -n cf-system expose service nats --name nats-external --type NodePort --port 4222 --target-port 4222
	kubectl -n cf-system expose service log-cache-syslog --name log-cache-syslog-external --type NodePort --port 8082 --target-port 8082

	local node_ip
	node_ip="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
	node_port() { kubectl -n cf-system get service "$1" -o jsonpath="{.spec.ports[?(@.port==$2)].nodePort}"; }
	forward() { printf 'listen port-%s\n  bind :%s\n  server cf %s:%s\n' "$1" "$1" "${node_ip}" "$2"; }
	{
		printf 'defaults\n  mode tcp\n  timeout connect 5s\n  timeout client 1h\n  timeout server 1h\n'
		forward 443 "$(node_port istio-gateway-istio 443)"
		forward 4222 "$(node_port nats-external 4222)"
		forward 8082 "$(node_port log-cache-syslog-external 8082)"
	} > "${work_dir}/haproxy.cfg"
	chmod 755 "${work_dir}" && chmod 644 "${work_dir}/haproxy.cfg"
	cat "${work_dir}/haproxy.cfg"

	docker create --name cf-proxy --network "${bosh_network}" --ip "${cf_proxy_ip}" \
		-v "${work_dir}/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" haproxy:3.2-alpine
	docker network connect kind cf-proxy
	docker start cf-proxy

	curl --silent --show-error --fail --insecure --retry 10 --retry-delay 3 --retry-all-errors --output /dev/null \
		--resolve "api.${system_domain}:443:${cf_proxy_ip}" "https://api.${system_domain}/v3/info"
	echo "CF API answers through ${cf_proxy_ip}"
}

create_uaa_client() {
	step "Creating the UAA client"
	local token
	token="$(curl --silent --show-error --fail --insecure -u "admin:${UAA_ADMIN_SECRET}" \
		-d grant_type=client_credentials "https://uaa.${system_domain}/oauth/token" | jq -r .access_token)"
	jq -n --arg id "${client_id}" --arg secret "${client_secret}" '{
		client_id: $id, client_secret: $secret, authorized_grant_types: ["client_credentials"],
		authorities: ["cloud_controller.read", "cloud_controller.admin", "uaa.resource", "logs.admin",
			"routing.routes.write", "routing.routes.read", "routing.router_groups.read"]}' |
		curl --silent --show-error --fail-with-body --insecure -H "Authorization: Bearer ${token}" \
			-H 'Content-Type: application/json' --data @- --output /dev/null "https://uaa.${system_domain}/oauth/clients"
}

deploy() {
	step "Uploading the stemcell"
	bosh -n upload-stemcell --sha1 "${STEMCELL_SHA}" "${STEMCELL_URL}"

	step "Uploading the release"
	bosh -n upload-release "${release_tarball}"

	step "Deploying app-autoscaler"
	bosh cloud-config > "${work_dir}/cloud-config.yml"
	bosh -n update-cloud-config "${work_dir}/cloud-config.yml" -o ci/kind/cloud-config.yml
	bosh -n -d autoscaler deploy templates/app-autoscaler.yml \
		-o operations/add-releases.yml \
		-o operations/add-postgres-variables.yml \
		-o operations/connect_to_postgres_with_certs.yml \
		-o operations/add-extra-plan.yml \
		-o operations/enable-log-cache-via-uaa.yml \
		-o ci/kind/connect-to-kind-cf.yml \
		-v deployment_name=autoscaler \
		-v system_domain="${system_domain}" \
		-v skip_ssl_validation=true \
		-v cf_client_id="${client_id}" \
		-v cf_client_secret="${client_secret}" \
		-v eventgenerator_uaa_client_id="${client_id}" \
		-v eventgenerator_uaa_client_secret="${client_secret}" \
		-v eventgenerator_uaa_skip_ssl_validation=true \
		-v service_broker_password="${SERVICE_BROKER_PASSWORD}" \
		-v cf_proxy_ip="${cf_proxy_ip}" \
		--var-file cf_ca="${certs}/ca.crt" \
		--var-file cf_cert="${certs}/all-in-one.crt" \
		--var-file cf_key="${certs}/all-in-one.key" \
		--var-file metricscollector_ca_cert="${certs}/ca.crt" \
		--var-file metricscollector_client_cert="${certs}/all-in-one.crt" \
		--var-file metricscollector_client_key="${certs}/all-in-one.key"
}

check_api() {
	step "Checking the autoscaler API through the CF router"
	curl --silent --show-error --fail --insecure --retry 24 --retry-delay 5 --retry-all-errors \
		"https://autoscaler.${system_domain}/v1/info"
}

register_broker() {
	step "Registering the service broker"
	cf create-service-broker autoscaler autoscaler-broker-user "${SERVICE_BROKER_PASSWORD}" \
		"https://autoscalerservicebroker.${system_domain}"
	cf service-access -b autoscaler
}

pushd "${DIRECTOR_PATH}" > /dev/null
# shellcheck source=/dev/null
source bosh-env
popd > /dev/null

connect_networks
create_uaa_client
deploy
check_api
register_broker
