package workspaces

# Design-Time Governance (Entity: Workspace, Event: On Save)
# Unlike TFC Sentinel — which only evaluates AFTER a plan runs — Harness OPA can also validate
# workspace configuration at save time before a runner even starts.

in_scope {
    startswith(input.workspace.identifier, "tofu_")
}

deny[msg] {
    in_scope
    input.workspace.provisioner != "opentofu"
    msg := sprintf(
        "⛔ Workspace '%s' uses provisioner '%s'. New workspaces must use 'opentofu'.",
        [input.workspace.identifier, input.workspace.provisioner]
    )
}
