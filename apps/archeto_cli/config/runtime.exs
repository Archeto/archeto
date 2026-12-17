import Config

# The CLI reads WARDMAST_HOST / WARDMAST_WORKSPACE (with ARB_HOST / ARB_WORKSPACE
# fallback via Archeto.Env) and ARB_TOKEN at call-site (see ArchetoCli.Client
# and ArchetoCli.Workspace). There is no server-side config (SECRET_KEY_BASE,
# DATABASE_PATH, endpoint bind config) here — those belong to the archeto_web
# release, not the escript.
