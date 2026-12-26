// Multi-tiered VPC with RDS Multi-AZ and a scaling policy
//
// Builds on ../multi-tiered-vpc, which had one single point of failure left: a
// MariaDB server in us-east-1a. Here RDS runs the database with a standby in the
// second Availability Zone (AZ), and the app tier grows and shrinks with load.
//
// How a request flows:
//   visitor -> internet gateway -> load balancer (public subnets)
//           -> app servers (private subnets) -> RDS primary (private subnet)
//
// How the passwords flow (none of them reach Terraform state or user data):
//   admin login -> made by RDS, kept in Secrets Manager, read by the setup server
//   app login   -> made by the setup server, read by the app servers
//
// How the private servers reach out:
//   S3 traffic      -> S3 gateway endpoint (free)
//   everything else -> the NAT gateway in the same AZ -> internet gateway
//
// Cost warning: the NAT gateways, load balancer, public IPv4 addresses and both
// database instances bill by the hour even when idle. Run `terraform destroy` when you are done.

terraform {
  required_version = ">=1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

// The AZs and the S3 endpoint below are hard-coded to us-east-1.
// If you change the region, change those too.
provider "aws" {
  region = "us-east-1"
}

// ---------------------------------------------------------------------------
// Network: the VPC and its four subnets
// ---------------------------------------------------------------------------

// The private network everything else lives in (65,536 addresses)
resource "aws_vpc" "my_vpc" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "MyVPC"
  }
}

// Public subnets, one per AZ: these hold the load balancer and the NAT gateways.
// No servers run here.
resource "aws_subnet" "public_subnet_az1" {
  vpc_id                  = aws_vpc.my_vpc.id
  cidr_block              = "10.0.0.0/24"
  availability_zone       = "us-east-1a"
  map_public_ip_on_launch = true

  tags = {
    Name = "Public-Subnet-AZ1"
  }
}

resource "aws_subnet" "public_subnet_az2" {
  vpc_id                  = aws_vpc.my_vpc.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "us-east-1b"
  map_public_ip_on_launch = true

  tags = {
    Name = "Public-Subnet-AZ2"
  }
}

// Private subnets, one per AZ: these hold the app servers and the database.
// Nothing here gets a public IP.
resource "aws_subnet" "private_subnet_az1" {
  vpc_id            = aws_vpc.my_vpc.id
  cidr_block        = "10.0.2.0/24"
  availability_zone = "us-east-1a"

  tags = {
    Name = "Private-Subnet-AZ1"
  }
}

resource "aws_subnet" "private_subnet_az2" {
  vpc_id            = aws_vpc.my_vpc.id
  cidr_block        = "10.0.3.0/24"
  availability_zone = "us-east-1b"

  tags = {
    Name = "Private-Subnet-AZ2"
  }
}

// ---------------------------------------------------------------------------
// Public routing: internet gateway
// ---------------------------------------------------------------------------

// The VPC's door to the internet, in both directions. AWS runs it redundantly
// across AZs, so one is enough.
resource "aws_internet_gateway" "MyIGW" {
  vpc_id = aws_vpc.my_vpc.id

  tags = {
    Name = "MyIGW"
  }
}

// Both public subnets can share a route table because they share the internet gateway
resource "aws_route_table" "Public-RT" {
  vpc_id = aws_vpc.my_vpc.id

  tags = {
    Name = "Public-RT"
  }
}

// This route is what makes the subnets "public": anything not addressed to the
// VPC itself goes to the internet gateway
resource "aws_route" "public_internet_access" {
  route_table_id         = aws_route_table.Public-RT.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.MyIGW.id
}

// Attach the route table to each public subnet
resource "aws_route_table_association" "public_route_table_az1" {
  subnet_id      = aws_subnet.public_subnet_az1.id
  route_table_id = aws_route_table.Public-RT.id
}

resource "aws_route_table_association" "public_route_table_az2" {
  subnet_id      = aws_subnet.public_subnet_az2.id
  route_table_id = aws_route_table.Public-RT.id
}

// ---------------------------------------------------------------------------
// Private routing: one NAT gateway per AZ
//
// A NAT gateway lets private servers start connections to the internet without
// letting the internet start connections to them. Each one lives in a single AZ,
// so each AZ gets its own: if us-east-1a fails, us-east-1b still has a way out.
// ---------------------------------------------------------------------------

// Each NAT gateway needs a fixed public IP (an Elastic IP)
resource "aws_eip" "nat_eip_az1" {
  domain = "vpc"

  tags = {
    Name = "NAT-Gateway-EIP-AZ1"
  }
}

resource "aws_eip" "nat_eip_az2" {
  domain = "vpc"

  tags = {
    Name = "NAT-Gateway-EIP-AZ2"
  }
}

// NAT gateways sit in the public subnets because they need the internet gateway.
// Terraform can't infer that dependency from the references, hence depends_on.
resource "aws_nat_gateway" "nat_gateway_az1" {
  subnet_id     = aws_subnet.public_subnet_az1.id
  allocation_id = aws_eip.nat_eip_az1.id

  tags = {
    Name = "NAT-Gateway-AZ1"
  }

  depends_on = [aws_internet_gateway.MyIGW]
}

resource "aws_nat_gateway" "nat_gateway_az2" {
  subnet_id     = aws_subnet.public_subnet_az2.id
  allocation_id = aws_eip.nat_eip_az2.id

  tags = {
    Name = "NAT-Gateway-AZ2"
  }

  depends_on = [aws_internet_gateway.MyIGW]
}

// A route table can hold only one 0.0.0.0/0 route, so sending each AZ to its own
// NAT gateway takes one private route table per AZ
resource "aws_route_table" "Private-RT-AZ1" {
  vpc_id = aws_vpc.my_vpc.id

  tags = {
    Name = "Private-RT-AZ1"
  }
}

resource "aws_route_table" "Private-RT-AZ2" {
  vpc_id = aws_vpc.my_vpc.id

  tags = {
    Name = "Private-RT-AZ2"
  }
}

// Send each AZ's outbound traffic to the NAT gateway in that same AZ
resource "aws_route" "private_nat_access_az1" {
  route_table_id         = aws_route_table.Private-RT-AZ1.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.nat_gateway_az1.id
}

resource "aws_route" "private_nat_access_az2" {
  route_table_id         = aws_route_table.Private-RT-AZ2.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.nat_gateway_az2.id
}

// Attach each private route table to its subnet
resource "aws_route_table_association" "private_route_table_az1" {
  subnet_id      = aws_subnet.private_subnet_az1.id
  route_table_id = aws_route_table.Private-RT-AZ1.id
}

resource "aws_route_table_association" "private_route_table_az2" {
  subnet_id      = aws_subnet.private_subnet_az2.id
  route_table_id = aws_route_table.Private-RT-AZ2.id
}

// ---------------------------------------------------------------------------
// S3 gateway endpoint
//
// AWS adds a route for S3's addresses to the route tables listed here. It is more
// specific than 0.0.0.0/0, so S3 traffic takes the endpoint and skips the NAT
// gateway's per-GB charge. Gateway endpoints are free.
// ---------------------------------------------------------------------------

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.my_vpc.id
  service_name      = "com.amazonaws.us-east-1.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids = [
    aws_route_table.Private-RT-AZ1.id,
    aws_route_table.Private-RT-AZ2.id,
  ]

  tags = {
    Name = "S3-Gateway-Endpoint"
  }
}

// ---------------------------------------------------------------------------
// Chained security groups: internet -> ALB-SG -> AppServerSG -> DBServerSG
//                                                 DBSetupSG  -> DBServerSG
//
// Each tier accepts traffic only from the tier in front of it. The rules name a
// security group instead of an IP range, so they keep working as Auto Scaling
// adds and removes servers.
// ---------------------------------------------------------------------------

resource "aws_security_group" "ALB-SG" {
  name        = "ALB-SG"
  description = "Security Group for the load balancer"
  vpc_id      = aws_vpc.my_vpc.id

  tags = {
    Name = "ALB-SG"
  }
}

resource "aws_security_group" "AppServerSG" {
  name        = "AppServerSG"
  description = "Security Group for app servers"
  vpc_id      = aws_vpc.my_vpc.id

  tags = {
    Name = "AppServerSG"
  }
}

resource "aws_security_group" "DBServerSG" {
  name        = "DBServerSG"
  description = "Security Group for Database servers"
  vpc_id      = aws_vpc.my_vpc.id

  tags = {
    Name = "DBServerSG"
  }
}

// Worn by the setup server that creates the table. Nothing may connect to it.
resource "aws_security_group" "DBSetupSG" {
  name        = "DBSetupSG"
  description = "Security Group for the one-time database setup server"
  vpc_id      = aws_vpc.my_vpc.id

  tags = {
    Name = "DBSetupSG"
  }
}

// Link 1: the load balancer is the only thing open to the internet
resource "aws_vpc_security_group_ingress_rule" "alb_http_80" {
  security_group_id = aws_security_group.ALB-SG.id
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Allow HTTP traffic from anywhere"
}

// Link 2: app servers accept HTTP only from the load balancer
resource "aws_vpc_security_group_ingress_rule" "app_http_from_alb" {
  security_group_id            = aws_security_group.AppServerSG.id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.ALB-SG.id
  description                  = "Allow HTTP from the load balancer only"
}

// Link 3: the database accepts MySQL only from app servers and the setup server
resource "aws_vpc_security_group_ingress_rule" "mysql_from_app_sg" {
  security_group_id            = aws_security_group.DBServerSG.id
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
  referenced_security_group_id = aws_security_group.AppServerSG.id
  description                  = "Allow MySQL from app servers only"
}

resource "aws_vpc_security_group_ingress_rule" "mysql_from_setup_sg" {
  security_group_id            = aws_security_group.DBServerSG.id
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
  referenced_security_group_id = aws_security_group.DBSetupSG.id
  description                  = "Allow MySQL from the setup server"
}

// Outbound rules. AWS normally allows all outbound traffic, but Terraform removes
// that default rule, so each tier has to be given what it needs.

// The load balancer only ever talks to the app servers (requests and health checks)
resource "aws_vpc_security_group_egress_rule" "alb_to_app" {
  security_group_id            = aws_security_group.ALB-SG.id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = aws_security_group.AppServerSG.id
  description                  = "Allow HTTP to app servers only"
}

// App and setup servers download packages at boot. "-1" means every protocol.
// The database gets no outbound rule: RDS never starts a connection of its own.
resource "aws_vpc_security_group_egress_rule" "app_all_out" {
  security_group_id = aws_security_group.AppServerSG.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Allow all outbound traffic (via NAT)"
}

resource "aws_vpc_security_group_egress_rule" "setup_all_out" {
  security_group_id = aws_security_group.DBSetupSG.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Allow all outbound traffic (via NAT)"
}

// ---------------------------------------------------------------------------
// Application Load Balancer (ALB)
//
// Three parts: the load balancer itself, a target group (the list of servers it
// can send to), and a listener (which port to accept, and where to forward it).
// ---------------------------------------------------------------------------

// Placed in both public subnets, so it keeps serving if one AZ fails
resource "aws_lb" "app" {
  name               = "app-alb"
  load_balancer_type = "application"
  security_groups    = [aws_security_group.ALB-SG.id]
  subnets            = [aws_subnet.public_subnet_az1.id, aws_subnet.public_subnet_az2.id]

  // An internet-facing ALB can't be created until the VPC has an internet gateway
  depends_on = [aws_internet_gateway.MyIGW]
}

// The Auto Scaling group adds and removes servers here automatically.
// The ALB requests /health.php from each one and only sends visitors to those that
// answer. That page deliberately doesn't use the database: if it did, a database
// outage would make Auto Scaling replace every healthy app server, over and over.
resource "aws_lb_target_group" "app" {
  name     = "app-servers"
  port     = 80
  protocol = "HTTP"
  vpc_id   = aws_vpc.my_vpc.id

  health_check {
    path = "/health.php"
  }
}

// Accept HTTP on port 80 and forward it to the app servers
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.app.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}

// ---------------------------------------------------------------------------
// Database: RDS with a standby in the second AZ
// ---------------------------------------------------------------------------

// Where RDS may place the database. It needs subnets in at least two AZs so the
// standby can go in a different one from the primary.
resource "aws_db_subnet_group" "app" {
  name       = "app-db"
  subnet_ids = [aws_subnet.private_subnet_az1.id, aws_subnet.private_subnet_az2.id]

  tags = {
    Name = "app-db"
  }
}

resource "aws_db_instance" "app" {
  identifier     = "app-db"
  engine         = "mariadb"
  engine_version = "11.4"
  instance_class = "db.t3.micro"
  db_name        = "demo"

  // Every write goes to the primary and to a standby in the other AZ. The standby
  // takes over if the primary fails; until then it can't be read from.
  multi_az               = true
  db_subnet_group_name   = aws_db_subnet_group.app.name
  vpc_security_group_ids = [aws_security_group.DBServerSG.id]

  // RDS makes up the admin password, stores it in Secrets Manager and changes it
  // every seven days. Terraform only ever sees the secret's ARN.
  username                    = "admin"
  manage_master_user_password = true

  storage_type      = "gp3"
  allocated_storage = 20
  storage_encrypted = true

  // Multi-AZ copies mistakes to the standby too, so it doesn't replace backups
  backup_retention_period = 1

  // Demo only: destroy deletes the data for good. For real data, set this to false
  // and give final_snapshot_identifier a name.
  skip_final_snapshot = true

  tags = {
    Name = "app-db"
  }
}

// ---------------------------------------------------------------------------
// The app's own database login
//
// Terraform creates an empty secret. The setup server below makes up the password
// and writes it here, so it never appears in terraform.tfstate or in user data.
// ---------------------------------------------------------------------------

resource "aws_secretsmanager_secret" "db_app" {
  name        = "app-db/app-user"
  description = "Password of the database user the app servers log in with"

  // Demo only: delete at once, so the name is free for the next apply. The default
  // keeps a deleted secret recoverable for 30 days.
  recovery_window_in_days = 0
}

// ---------------------------------------------------------------------------
// IAM: which server may read which secret
// ---------------------------------------------------------------------------

// Both roles are for EC2 instances
data "aws_iam_policy_document" "ec2_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

// App servers can read the app's password and nothing else
resource "aws_iam_role" "app_server" {
  name               = "AppServerRole"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

data "aws_iam_policy_document" "app_server" {
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.db_app.arn]
  }
}

resource "aws_iam_role_policy" "app_server" {
  name   = "read-app-password"
  role   = aws_iam_role.app_server.id
  policy = data.aws_iam_policy_document.app_server.json
}

resource "aws_iam_instance_profile" "app_server" {
  name = "AppServerProfile"
  role = aws_iam_role.app_server.name
}

// The setup server can read the admin login and write the app's password
resource "aws_iam_role" "db_setup" {
  name               = "DBSetupRole"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

data "aws_iam_policy_document" "db_setup" {
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_db_instance.app.master_user_secret[0].secret_arn]
  }

  statement {
    actions   = ["secretsmanager:PutSecretValue"]
    resources = [aws_secretsmanager_secret.db_app.arn]
  }
}

resource "aws_iam_role_policy" "db_setup" {
  name   = "read-admin-write-app-password"
  role   = aws_iam_role.db_setup.id
  policy = data.aws_iam_policy_document.db_setup.json
}

resource "aws_iam_instance_profile" "db_setup" {
  name = "DBSetupProfile"
  role = aws_iam_role.db_setup.name
}

// ---------------------------------------------------------------------------
// Database setup server
//
// RDS has no user data, so something inside the VPC has to create the table and
// the app's login. This server does that once and shuts itself down, so "stopped"
// means it worked. If it is still running after ten minutes, a step failed.
// ---------------------------------------------------------------------------

resource "aws_instance" "db_setup" {
  ami                    = data.aws_ami.amazon_linux_2023.id
  instance_type          = "t2.micro"
  subnet_id              = aws_subnet.private_subnet_az1.id
  vpc_security_group_ids = [aws_security_group.DBSetupSG.id]
  iam_instance_profile   = aws_iam_instance_profile.db_setup.name

  // Require IMDSv2, as on the app servers
  metadata_options {
    http_tokens = "required"
  }

  // The connection uses TLS because the new password travels inside the SQL.
  // REQUIRE SSL holds the app to the same rule every time it logs in.
  user_data = <<-EOF
    #!/bin/bash
    set -euo pipefail
    dnf install -y mariadb105 jq openssl
    curl -fsS --retry 5 -o /etc/pki/rds-ca.pem https://truststore.pki.rds.amazonaws.com/us-east-1/us-east-1-bundle.pem

    until ADMIN=$(aws secretsmanager get-secret-value --region us-east-1 \
      --secret-id '${aws_db_instance.app.master_user_secret[0].secret_arn}' \
      --query SecretString --output text); do sleep 10; done
    APP_PASSWORD=$(openssl rand -hex 24)

    MYSQL_PWD=$(jq -r .password <<<"$ADMIN") mysql \
      --host='${aws_db_instance.app.address}' --user="$(jq -r .username <<<"$ADMIN")" \
      --ssl-ca=/etc/pki/rds-ca.pem --ssl-verify-server-cert <<SQL
    CREATE TABLE IF NOT EXISTS demo.visits (
      az VARCHAR(20) PRIMARY KEY,
      total BIGINT NOT NULL
    );
    CREATE OR REPLACE USER 'app'@'10.0.%' IDENTIFIED BY '$APP_PASSWORD' REQUIRE SSL;
    GRANT SELECT, INSERT, UPDATE ON demo.* TO 'app'@'10.0.%';
    SQL

    aws secretsmanager put-secret-value --region us-east-1 \
      --secret-id '${aws_secretsmanager_secret.db_app.arn}' \
      --secret-string "$APP_PASSWORD" > /dev/null
    shutdown -h now
  EOF

  tags = {
    Name = "DBSetup"
  }

  // A newer Amazon Linux image is no reason to run the setup again: that would
  // change the app's password under the running servers
  lifecycle {
    ignore_changes = [ami]
  }

  // User data runs once, so everything it needs has to exist before the first boot
  depends_on = [
    aws_route.private_nat_access_az1,
    aws_route_table_association.private_route_table_az1,
    aws_vpc_endpoint.s3,
    aws_vpc_security_group_egress_rule.setup_all_out,
    aws_vpc_security_group_ingress_rule.mysql_from_setup_sg,
    aws_iam_role_policy.db_setup,
  ]
}

// ---------------------------------------------------------------------------
// App servers: launch template, Auto Scaling group and scaling policy
// ---------------------------------------------------------------------------

// Look up the newest Amazon Linux 2023 image instead of hard-coding an AMI ID.
// ../aws-vpcs used Amazon Linux 2, which AWS stopped supporting on 2026-06-30.
data "aws_ami" "amazon_linux_2023" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }

  filter {
    name   = "state"
    values = ["available"]
  }
}

// The recipe the Auto Scaling group follows for every server it launches
resource "aws_launch_template" "app" {
  name_prefix            = "app-server-"
  image_id               = data.aws_ami.amazon_linux_2023.id
  instance_type          = "t2.micro"
  vpc_security_group_ids = [aws_security_group.AppServerSG.id]

  // Lets the server read the app's database password from Secrets Manager
  iam_instance_profile {
    arn = aws_iam_instance_profile.app_server.arn
  }

  // Report CPU every minute instead of every five, so the scaling policy reacts sooner
  monitoring {
    enabled = true
  }

  // Require IMDSv2: the instance metadata service only answers requests with a token
  metadata_options {
    http_tokens = "required"
  }

  // Runs once at first boot:
  //   1. Install Apache and PHP, and fetch the certificates that prove a database
  //      really is RDS.
  //   2. Ask the metadata service which AZ this server is in.
  //   3. Write the demo page. Each request saves a visit to the database, then shows
  //      the totals per AZ. All servers show the same numbers because they share it.
  //   4. Start answering, then wait for the setup server to store the password.
  //   5. Give PHP its settings as environment variables. They stay out of the web
  //      root, so Apache can never serve the password as a file. The read timeout
  //      stops a request from hanging when the database goes away mid-query.
  // Launch templates need user data base64 encoded.
  user_data = base64encode(<<-EOF
    #!/bin/bash
    dnf upgrade -y
    dnf install -y httpd php-fpm php-mysqlnd
    curl -fsS --retry 5 -o /etc/pki/rds-ca.pem https://truststore.pki.rds.amazonaws.com/us-east-1/us-east-1-bundle.pem

    TOKEN=$(curl -s -X PUT -H "X-aws-ec2-metadata-token-ttl-seconds: 60" http://169.254.169.254/latest/api/token)
    AZ=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/availability-zone)

    echo '<?php echo "ok";' > /var/www/html/health.php

    cat > /var/www/html/index.php <<'PHP'
    <?php
    $rows = [];
    $error = false;
    try {
        $db = new PDO(
            'mysql:host=' . getenv('DB_HOST') . ';dbname=demo;charset=utf8mb4',
            'app',
            getenv('DB_PASSWORD'),
            [PDO::ATTR_TIMEOUT => 3, PDO::MYSQL_ATTR_SSL_CA => '/etc/pki/rds-ca.pem']
        );
        // One row per AZ, so each visit costs the same however many came before.
        $db->prepare('INSERT INTO visits (az, total) VALUES (?, 1) ON DUPLICATE KEY UPDATE total = total + 1')->execute([getenv('AZ')]);
        $rows = $db->query('SELECT az, total FROM visits ORDER BY az')->fetchAll();
    } catch (PDOException $e) {
        error_log($e->getMessage());
        http_response_code(503);
        $error = true;
    }
    ?>
    <!DOCTYPE html>
    <html lang="en">
    <head><meta charset="utf-8"><title>Multi-tiered VPC demo</title></head>
    <body>
    <h1>Hello from <?= htmlspecialchars(gethostname()) ?> in <?= htmlspecialchars(getenv('AZ')) ?></h1>
    <?php if ($error): ?>
    <p>The database is not available.</p>
    <?php else: ?>
    <h2>Visits stored in the database</h2>
    <ul>
    <?php foreach ($rows as $row): ?>
    <li><?= htmlspecialchars($row['az']) ?>: <?= $row['total'] ?></li>
    <?php endforeach ?>
    </ul>
    <?php endif ?>
    </body>
    </html>
    PHP

    systemctl enable php-fpm httpd
    systemctl start php-fpm httpd

    until DB_PASSWORD=$(aws secretsmanager get-secret-value --region us-east-1 \
      --secret-id '${aws_secretsmanager_secret.db_app.arn}' \
      --query SecretString --output text); do sleep 10; done

    install -m 600 /dev/null /etc/php-fpm.d/zz-app.conf
    cat > /etc/php-fpm.d/zz-app.conf <<CONF
    [www]
    env[AZ] = $AZ
    env[DB_HOST] = ${aws_db_instance.app.address}
    env[DB_PASSWORD] = $DB_PASSWORD
    php_value[mysqlnd.net_read_timeout] = 5
    CONF
    systemctl restart php-fpm
  EOF
  )
}

// Keeps at least 2 servers running, balanced across the two private subnets, and
// replaces any that fail. The scaling policy below moves the count between 2 and 4.
// There is no desired_capacity here on purpose: Terraform would reset the count to
// it on every apply and undo whatever the policy had decided.
resource "aws_autoscaling_group" "app" {
  name                = "app-asg"
  min_size            = 2
  max_size            = 4
  vpc_zone_identifier = [aws_subnet.private_subnet_az1.id, aws_subnet.private_subnet_az2.id]
  target_group_arns   = [aws_lb_target_group.app.arn]

  // "ELB" also replaces servers that are running but fail the ALB health check, such
  // as when Apache has crashed. The default, "EC2", only notices a failed instance.
  // The grace period gives a new server 5 minutes to install before checks count.
  health_check_type         = "ELB"
  health_check_grace_period = 300

  // Installing packages keeps a new server's CPU busy. Leave it out of the average
  // until it has settled, or the group would scale out because it scaled out.
  default_instance_warmup = 300

  // Publish the server count to CloudWatch, to chart next to CPU (no charge)
  enabled_metrics = ["GroupInServiceInstances"]

  launch_template {
    id      = aws_launch_template.app.id
    version = aws_launch_template.app.latest_version
  }

  // A new launch template version only applies to servers launched after it. This
  // replaces the running ones too, keeping at least half in service.
  instance_refresh {
    strategy = "Rolling"

    preferences {
      min_healthy_percentage = 50
    }
  }

  tag {
    key                 = "Name"
    value               = "AppServer"
    propagate_at_launch = true
  }

  // User data downloads packages at boot and is not retried, so the way out to the
  // internet has to exist before the first server starts
  depends_on = [
    aws_route.private_nat_access_az1,
    aws_route.private_nat_access_az2,
    aws_route_table_association.private_route_table_az1,
    aws_route_table_association.private_route_table_az2,
    aws_vpc_endpoint.s3,
    aws_vpc_security_group_egress_rule.app_all_out,
  ]
}

// Works like a thermostat: adds servers when average CPU stays above 50%, removes
// them when it stays well below. AWS creates and manages the two alarms it needs.
resource "aws_autoscaling_policy" "cpu" {
  name                   = "cpu-50-percent"
  autoscaling_group_name = aws_autoscaling_group.app.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    target_value = 50

    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
  }
}

// ---------------------------------------------------------------------------
// Outputs
// ---------------------------------------------------------------------------

// Printed after apply. Refresh the page a few times to see both AZs answer.
output "alb_dns_name" {
  description = "Open http://<this address> to reach the app"
  value       = aws_lb.app.dns_name
}
