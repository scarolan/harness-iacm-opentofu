package terraform

import future.keywords.in

required_tags := {"Environment", "CostCenter"}
governed_types := {"aws_dynamodb_table", "aws_s3_bucket", "aws_lambda_function", "aws_instance"}

safe_map(obj, key) = m {
    m := obj[key]
    is_object(m)
} else = {}

deny[msg] {
    resource := input.resource_changes[_]
    resource.type in governed_types
    not "delete" in resource.change.actions
    resource.change.after != null
    merged_tags := object.union(
        safe_map(resource.change.after, "tags"),
        safe_map(resource.change.after, "tags_all")
    )
    required_tag := required_tags[_]
    val := object.get(merged_tags, required_tag, "")
    val == ""
    msg := sprintf(
        "⛔ BLOCKED [Tagging]: Resource %s (%s) is missing mandatory tag '%s'.",
        [resource.address, resource.type, required_tag]
    )
}

deny[msg] {
    resource := input.resource_changes[_]
    resource.type in governed_types
    not "delete" in resource.change.actions
    resource.change.after != null
    merged_tags := object.union(
        safe_map(resource.change.after, "tags"),
        safe_map(resource.change.after, "tags_all")
    )
    cc := object.get(merged_tags, "CostCenter", "")
    cc != ""
    not regex.match(`^CC-[0-9]{4,}$`, cc)
    msg := sprintf(
        "⛔ BLOCKED [Tagging]: Resource %s CostCenter '%s' must match format 'CC-XXXX' (e.g. CC-1042).",
        [resource.address, cc]
    )
}
