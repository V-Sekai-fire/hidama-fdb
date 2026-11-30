import Lake
open Lake DSL

package «hidama-spec»

@[default_target]
lean_lib Hidama

@[default_target]
lean_exe «etnf-golden» where
  root := `Hidama.GoldenReplay
