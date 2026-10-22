#!/usr/bin/env bash
# Create (or complete) one end-to-end run on AWS: two security groups,
# the instances in ROLES (default: lib.sh's ROLE_TABLE less its
# OPT_IN_ROLES, so k8s only when named), and their Elastic IPs. Safe to
# re-run; it only adds what is missing.
#
# Before it creates anything it counts the EIPs the roles still need
# against the region's quota (L-0263D0A3, 5 by default; the account is
# shared, so production's EIPs count too) and refuses when they do not
# fit. Without service-quotas access it only warns.
#
#   E2E_RUN=e2e1 ... scripts/byoh/test/aws-e2e/up.sh [role...]
#
# Data planes get no inbound rule from the internet: VM ingress stays
# closed until host_guard (M7) exists. The control plane takes SSH and
# 443 from the operator address only, and 80 from anywhere for ACME.
# The one opt-in exception: K8S_E2E_PUBLIC=1 with role k8s lets the data
# planes take tcp 443 and the k8s-e2e Service port (K8S_E2E_SERVICE_PORT,
# 8080) from the operator /32 and the control plane's public /32, for
# k8s-e2e.sh's public-endpoint checks.
#
# A role with secondary IPs gets $STATE_DIR/<role>-pools.yaml (pools.yaml
# version 2, as terraform/aws-byoh writes it): each secondary IP a fabric
# /32, nat with its EIP as external, or internal without one.
source "$(dirname "$0")/lib.sh"

roles=("$@")
if [[ ${#roles[@]} -eq 0 ]]; then
  mapfile -t roles < <(default_roles)
fi

vpc_project=$(aws ec2 describe-vpcs --vpc-ids "$E2E_VPC" --query "Vpcs[0].Tags[?Key=='Project'].Value|[0]" --output text)
[[ $vpc_project == "$PROJECT_TAG" ]] || { echo "refusing: $E2E_VPC is not tagged Project=$PROJECT_TAG" >&2; exit 2; }

# The EIPs the roles still need: each role's count less what the run
# already holds for it (a rerun needs none).
need_eips=0
for role in "${roles[@]}"; do
  want=$(role_eip_count "$role")
  ((want > 0)) || continue
  have=$(aws ec2 describe-addresses --filters "Name=tag:Project,Values=$PROJECT_TAG" "Name=tag:E2E,Values=$E2E_RUN" "Name=tag:Role,Values=$role" \
    --query 'length(Addresses)' --output text)
  if ((want > have)); then need_eips=$((need_eips + want - have)); fi
done
if ((need_eips > 0)); then
  quota=$(aws service-quotas get-service-quota --service-code ec2 --quota-code L-0263D0A3 --query Quota.Value --output text 2>/dev/null || true)
  used=$(aws ec2 describe-addresses --query 'length(Addresses)' --output text)
  if [[ $quota =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    quota=${quota%.*}
    if ((used + need_eips > quota)); then
      echo "refusing: roles ${roles[*]} need $need_eips more Elastic IPs, and $AWS_REGION has $used of its $quota (quota L-0263D0A3, the whole account)." >&2
      echo "Ask for more (aws service-quotas request-service-quota-increase --service-code ec2 --quota-code L-0263D0A3 --desired-value $((used + need_eips))) or name fewer roles." >&2
      exit 2
    fi
  else
    echo "warning: could not read the Elastic IP quota (L-0263D0A3); roles ${roles[*]} need $need_eips more and $AWS_REGION has $used; an allocation the quota refuses stops up.sh after the instances are launched" >&2
  fi
fi

ensure_sg() { # ctrl|data
  local id
  id=$(sg_of "$1")
  if [[ -z $id ]]; then
    id=$(aws ec2 create-security-group --vpc-id "$E2E_VPC" --group-name "$(name_of "$1")" \
      --description "ubicloud BYOH e2e $E2E_RUN $1" \
      --tag-specifications "$(tag_spec security-group "sg-$1")" --query GroupId --output text)
    echo "created security group $1 $id" >&2
  fi
  echo "$id"
}

allow() { # sg-id ip-permissions-json
  aws ec2 authorize-security-group-ingress --group-id "$1" --ip-permissions "$2" >/dev/null 2>&1 || true
}

SG_CTRL=$(ensure_sg ctrl)
SG_DATA=$(ensure_sg data)
allow "$SG_CTRL" "[{\"IpProtocol\":\"tcp\",\"FromPort\":22,\"ToPort\":22,\"IpRanges\":[{\"CidrIp\":\"$E2E_OPERATOR_CIDR\"}]}]"
allow "$SG_CTRL" "[{\"IpProtocol\":\"tcp\",\"FromPort\":443,\"ToPort\":443,\"IpRanges\":[{\"CidrIp\":\"$E2E_OPERATOR_CIDR\"}]}]"
allow "$SG_CTRL" '[{"IpProtocol":"tcp","FromPort":80,"ToPort":80,"IpRanges":[{"CidrIp":"0.0.0.0/0"}]}]'
allow "$SG_DATA" "[{\"IpProtocol\":\"-1\",\"UserIdGroupPairs\":[{\"GroupId\":\"$SG_CTRL\"},{\"GroupId\":\"$SG_DATA\"}]}]"

AMI=$(aws ssm get-parameter --name /aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id --query Parameter.Value --output text)
{ echo "SG_CTRL=$SG_CTRL"; echo "SG_DATA=$SG_DATA"; echo "AMI=$AMI"; } >>"$STATE_DIR/state"

for role in "${roles[@]}"; do
  type=$(role_type "$role"); root=$(role_field "$role" 2); nested=$(role_field "$role" 3)
  secondaries=$(role_field "$role" 4); extra=$(role_field "$role" 6); ud=$(role_field "$role" 7)
  if [[ -n $(instance_of "$role") ]]; then
    echo "$role: exists"
    continue
  fi
  sg=$SG_DATA; [[ $role == ctrl ]] && sg=$SG_CTRL
  bdm="[{\"DeviceName\":\"/dev/sda1\",\"Ebs\":{\"VolumeSize\":$root,\"VolumeType\":\"gp3\",\"DeleteOnTermination\":true}}"
  [[ $extra -gt 0 ]] && bdm+=",{\"DeviceName\":\"/dev/sdf\",\"Ebs\":{\"VolumeSize\":$extra,\"VolumeType\":\"gp3\",\"DeleteOnTermination\":true}}"
  bdm+="]"
  nic="{\"DeviceIndex\":0,\"SubnetId\":\"$E2E_SUBNET\",\"Groups\":[\"$sg\"],\"AssociatePublicIpAddress\":true"
  [[ $secondaries -gt 0 ]] && nic+=",\"SecondaryPrivateIpAddressCount\":$secondaries"
  nic+="}"
  # shellcheck disable=SC2054 # the commas belong to the option value
  args=(--image-id "$AMI" --instance-type "$type" --key-name "$E2E_KEY_NAME"
    --network-interfaces "[$nic]"
    --block-device-mappings "$bdm"
    --metadata-options HttpTokens=required,HttpEndpoint=enabled
    --tag-specifications "$(tag_spec instance "$role")" "$(tag_spec volume "$role")" "$(tag_spec network-interface "$role")")
  [[ $nested == yes ]] && args+=(--cpu-options NestedVirtualization=enabled)
  [[ $ud == data ]] && args+=(--user-data "file://$REPO/terraform/aws-byoh/user-data-data.sh")
  id=$(aws ec2 run-instances "${args[@]}" --query 'Instances[0].InstanceId' --output text)
  echo "$role: launched $id ($type)"
done

# ensure_eip ROLE ENI PRIVATE-IP: the run's EIP on that private IP,
# allocated and associated when it has none.
ensure_eip() {
  local e alloc
  e=$(aws ec2 describe-addresses --filters "Name=tag:E2E,Values=$E2E_RUN" "Name=tag:Role,Values=$1" "Name=private-ip-address,Values=$3" \
    --query 'Addresses[0].PublicIp' --output text)
  if [[ $e == None || -z $e ]]; then
    alloc=$(aws ec2 allocate-address --domain vpc --tag-specifications "$(tag_spec elastic-ip "$1")" --query AllocationId --output text)
    aws ec2 associate-address --allocation-id "$alloc" --network-interface-id "$2" --private-ip-address "$3" >/dev/null
    e=$(aws ec2 describe-addresses --allocation-ids "$alloc" --query 'Addresses[0].PublicIp' --output text)
  fi
  echo "$e"
}

# write_pools ROLE SECONDARIES EIPS: the role's pools.yaml (EIPS is
# private=public,...).
write_pools() {
  local ip ext
  {
    echo "version: 2"
    echo "ipv6_mode: ula"
    echo "routed_networks:"
    for ip in ${2//,/ }; do
      ext=$(tr , '\n' <<<"$3" | sed -n "s/^$ip=//p")
      echo "  - cidr: $ip/32"
      echo "    delivery: fabric"
      if [[ -n $ext ]]; then
        echo "    exposure: nat"
        echo "    external: {\"$ip\": \"$ext\"}"
      else
        echo "    exposure: internal"
      fi
    done
  } >"$STATE_DIR/$1-pools.yaml"
}

for role in "${roles[@]}"; do
  id=$(instance_of "$role")
  aws ec2 wait instance-running --instance-ids "$id"
  read -r priv pub eni < <(aws ec2 describe-instances --instance-ids "$id" \
    --query 'Reservations[0].Instances[0].[PrivateIpAddress,PublicIpAddress,NetworkInterfaces[0].NetworkInterfaceId]' --output text)
  # shellcheck disable=SC2016 # JMESPath literal, not shell
  secs=$(aws ec2 describe-network-interfaces --network-interface-ids "$eni" \
    --query 'NetworkInterfaces[0].PrivateIpAddresses[?Primary==`false`].PrivateIpAddress' --output text | tr '\t' ',')
  eip_on=$(role_field "$role" 5)
  eip=""
  eips=""
  if [[ $eip_on == primary ]]; then
    eip=$(ensure_eip "$role" "$eni" "$priv")
    pub=$eip
  elif [[ $eip_on == secondary ]]; then
    IFS=, read -r -a sec_list <<<"$secs"
    want=$(role_eips "$role")
    for ((i = 0; i < want && i < ${#sec_list[@]}; i++)); do
      e=$(ensure_eip "$role" "$eni" "${sec_list[i]}")
      eips+="${eips:+,}${sec_list[i]}=$e"
      [[ -n $eip ]] || eip=$e
    done
  fi
  [[ -z $secs ]] || write_pools "$role" "$secs" "$eips"
  {
    echo "${role^^}_ID=$id"; echo "${role^^}_PRIV=$priv"; echo "${role^^}_PUB=$pub"
    echo "${role^^}_SECONDARY=$secs"; echo "${role^^}_EIP=$eip"; echo "${role^^}_EIPS=$eips"
  } >>"$STATE_DIR/state"
  echo "$role: $id private=$priv public=$pub secondary=$secs eip=$eip${eips:+ eips=$eips}${secs:+ pools=$STATE_DIR/$role-pools.yaml}"
done

if [[ ${K8S_E2E_PUBLIC:-0} == 1 && " ${roles[*]} " == *" k8s "* ]]; then
  port=${K8S_E2E_SERVICE_PORT:-8080}
  [[ $port =~ ^[0-9]+$ ]] || { echo "K8S_E2E_SERVICE_PORT must be a port number" >&2; exit 2; }
  srcs=("$E2E_OPERATOR_CIDR")
  ctrl_pub=$(state CTRL_PUB)
  [[ -z $ctrl_pub || $ctrl_pub == None ]] || srcs+=("$ctrl_pub/32")
  for src in "${srcs[@]}"; do
    for p in 443 "$port"; do
      allow "$SG_DATA" "[{\"IpProtocol\":\"tcp\",\"FromPort\":$p,\"ToPort\":$p,\"IpRanges\":[{\"CidrIp\":\"$src\",\"Description\":\"k8s-e2e K8S_E2E_PUBLIC\"}]}]"
    done
  done
  echo "k8s: the data planes take tcp 443 and $port from ${srcs[*]} (K8S_E2E_PUBLIC=1)"
fi
