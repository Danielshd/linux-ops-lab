output "public_ip" {
  description = "Server public IP"
  value       = aws_instance.server.public_ip
}

output "instance_id" {
  description = "Instance ID, for SSM: aws ssm start-session --target <id>"
  value       = aws_instance.server.id
}

output "ansible_inventory" {
  description = "Paste into ansible/inventory/hosts.yml for the first run (as the bootstrap ubuntu user)"
  value       = <<-EOT
    all:
      hosts:
        lab:
          ansible_host: ${aws_instance.server.public_ip}
          ansible_user: ubuntu
  EOT
}
