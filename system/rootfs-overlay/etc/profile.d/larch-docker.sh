# Docker clients (docker-compose, …) use the user's rootless Podman API socket
# (podman.socket); same as /etc/environment.d/60-larch-docker.conf, for shells
# whose session didn't pass it on. A DOCKER_HOST already set wins.
if [ -z "${DOCKER_HOST-}" ] && [ -n "${XDG_RUNTIME_DIR-}" ]; then
    export DOCKER_HOST="unix://$XDG_RUNTIME_DIR/podman/podman.sock"
fi
