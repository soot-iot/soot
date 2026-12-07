import Config

# Ash 3.39 refuses to compile resources (the test fixtures here) unless
# the root project states how string length is counted.
config :ash, default_string_length_count: :codepoints

if File.exists?(Path.join([__DIR__, "#{config_env()}.exs"])) do
  import_config "#{config_env()}.exs"
end
