package terraform

import future.keywords.in

required_tags := {"Environment", "CostCenter"}
governed_types := {"aws_dynamodb_table", "aws_s3_bucket", "aws_lambda_function", "aws_instance"}

deny[msg] {
    resource := input.resource_changes[_]
    resource.type in governed_types
    not "delete" in resource.change.actions
    resource.change.after != null
    merged_tags := object.union(
        object.get(resource.change.after, "tags", {}),
        object.get(resource.change.after, "tags_all", {})
    )
    required_tag := required_tags[_]
    val := object.get(merged_tags, required_tag, "")
    val == ""
    msg := sprintf(
        "⛔ BLOCKED [Tagging]: Resource %s (%s) is missing mandatory tag '%s'.",
        [resource.address, resource.type, required_tag]
    )
}
