import Config

config :nous, finch: Nous.Finch

# Import environment specific config
import_config "#{config_env()}.exs"
