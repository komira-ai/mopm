# /etc/profile.d/mopm.sh of mopm's container image (packaging/image/Dockerfile): a login shell (E2B runs commands as `bash -l`)
# has the Mojo toolchain's telemetry off, as `docker run` has through the image's ENV.
export MODULAR_TELEMETRY_ENABLED=false
