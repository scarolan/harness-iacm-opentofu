package terraform

import future.keywords.in

allowed_instance_types := {"t2.micro", "t3.micro", "t3.small", "t3.medium"}

deny[msg] {
    resource := input.resource_changes[_]
    resource.type == "aws_dynamodb_table"
    not "delete" in resource.change.actions
    resource.change.after != null
    resource.change.after.billing_mode != "PAY_PER_REQUEST"
    msg := sprintf(
        "⛔ BLOCKED [Cost & Sizing]: DynamoDB table %s uses '%s' billing mode (%v RCU / %v WCU). Non-prod tables must use 'PAY_PER_REQUEST'.",
        [
            resource.address,
            resource.change.after.billing_mode,
            resource.change.after.read_capacity,
            resource.change.after.write_capacity,
        ]
    )
}

deny[msg] {
    resource := input.resource_changes[_]
    resource.type == "aws_lambda_function"
    not "delete" in resource.change.actions
    resource.change.after != null
    resource.change.after.memory_size > 1024
    msg := sprintf(
        "⛔ BLOCKED [Cost & Sizing]: Lambda %s requests %d MB memory (non-prod max: 1024 MB).",
        [resource.address, resource.change.after.memory_size]
    )
}

deny[msg] {
    resource := input.resource_changes[_]
    resource.type == "aws_instance"
    not "delete" in resource.change.actions
    resource.change.after != null
    resource.change.after.instance_type != null
    not resource.change.after.instance_type in allowed_instance_types
    msg := sprintf(
        "⛔ BLOCKED [Cost & Sizing]: Instance type '%s' on %s exceeds non-prod guardrails (allowed: %v).",
        [resource.change.after.instance_type, resource.address, allowed_instance_types]
    )
}
