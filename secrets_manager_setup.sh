#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# One-time script: create the Secrets Manager secret that stores RDS creds.
# Run this from your local machine or Cloud Shell BEFORE launching the EC2.
# ─────────────────────────────────────────────────────────────────────────────

REGION="us-east-1"
SECRET_NAME="lab4/rds/mysql/credentials"

# ── Replace these values with your actual RDS endpoint and credentials ────────
DB_HOST="your-rds-endpoint.rds.amazonaws.com"
DB_PORT=3306
DB_NAME="shop"
DB_USER="admin"
DB_PASS="YourStrongPassword123!"
# ─────────────────────────────────────────────────────────────────────────────

SECRET_VALUE=$(cat <<EOF
{
  "host":     "$DB_HOST",
  "port":     $DB_PORT,
  "dbname":   "$DB_NAME",
  "username": "$DB_USER",
  "password": "$DB_PASS"
}
EOF
)

# Create the secret (first time)
aws secretsmanager create-secret \
    --region "$REGION" \
    --name "$SECRET_NAME" \
    --description "RDS MySQL credentials for Shop Analytics app" \
    --secret-string "$SECRET_VALUE"

echo "✅ Secret '$SECRET_NAME' created in region $REGION"
echo "   Attach the IAM policy below to your EC2 Instance Profile / Role:"
echo ""
echo '{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": [
      "secretsmanager:GetSecretValue",
      "secretsmanager:DescribeSecret"
    ],
    "Resource": "arn:aws:secretsmanager:'"$REGION"':*:secret:'"$SECRET_NAME"'-*"
  }]
}'
