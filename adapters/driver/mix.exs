defmodule Hidama.MixProject do
  use Mix.Project

  # Consumed in dev as a GitHub dependency:
  #   {:hidama, github: "V-Sekai-fire/hidama-fdb", sparse: "adapters/driver"}
  # Hex.pm publishing is deferred to GA.
  def project do
    [
      app: :hidama,
      version: "0.0.0-dev",
      elixir: "~> 1.17",
      deps: deps()
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:ecto, "~> 3.12"}
    ]
  end
end
