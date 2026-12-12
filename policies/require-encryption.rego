package terraform

import future.keywords.in

deny[msg] {
    resource := input.resource_changes[_]
    resource.type == "aws_dynamodb_table"
    not "delete" in resource.change.actions
    resource.change.after != null
    sse_list := object.get(resource.change.after, "server_side_encryption", [])
    count([s | s := sse_list[_]; s.enabled == true]) == 0
    msg := sprintf(
        "⛔ BLOCKED [Encryption]: DynamoDB table %s must enable customer-managed KMS server_side_encryption.",
        [resource.address]
    )
}

deny[msg] {
    resource := input.resource_changes[_]
    resource.type == "aws_ebs_volume"
    not "delete" in resource.change.actions
    resource.change.after != null
    resource.change.after.encrypted != true
    msg := sprintf(
        "⛔ BLOCKED [Encryption]: EBS volume %s must have encryption = true.",
        [resource.address]
    )
}
