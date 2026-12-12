import Config

# Evaluated at boot inside the image. The CA bundle is where the builder puts it.
config :public_key, cacerts_path: System.get_env("UNIAPP_CACERTS") || "/etc/ssl/cacert.pem"
