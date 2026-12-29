/*
 * 백엔드 팀원이 개발 서버의 로그와 DB 를 직접 보는 IAM 사용자다 (docs/system-design/런치캐치_개발서버.md 10장).
 *
 * 허용하는 것은 셋뿐이다.
 *   개발 서버 MySQL 로의 SSM 포트 포워딩 (셸 접속은 안 된다)
 *   개발 앱 로그 읽기 (CloudWatch Logs /<project>/dev/app)
 *   팀 DB 계정 비밀번호 읽기 (SSM /<project>/dev/team-db-password)
 * 운영, S3, 다른 비밀값, 서버 셸은 모두 막힌다.
 *
 * 액세스 키는 Terraform 이 만들지 않는다. 비밀 키가 상태 파일에 평문으로 남기 때문이다.
 * aws iam create-access-key 로 발급하고, 팀에서 빠지면 목록에서 지우고 apply 한다.
 */

variable "dev_team_members" {
  description = "개발 서버 로그와 DB 에 접근할 팀원의 GitHub 아이디"
  type        = list(string)
  default     = ["yongmaru789", "muzimzz", "MinhyeokChoi99", "gyudongjeong"]
}

resource "aws_iam_group" "dev_team" {
  name = "${var.project}-dev-team"
}

data "aws_iam_policy_document" "dev_team" {
  # 스크립트가 개발 서버 인스턴스 ID 를 태그로 찾는다
  statement {
    sid       = "FindDevServer"
    effect    = "Allow"
    actions   = ["ec2:DescribeInstances"]
    resources = ["*"]
  }

  # 개발 서버로만, 포트 포워딩 문서로만 세션을 연다. 셸 세션(기본 문서)은 열 수 없다
  statement {
    sid       = "PortForwardToDevServer"
    effect    = "Allow"
    actions   = ["ssm:StartSession"]
    resources = ["arn:aws:ec2:${var.region}:${data.aws_caller_identity.current.account_id}:instance/*"]

    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Role"
      values   = ["dev-server"]
    }

    condition {
      test     = "BoolIfExists"
      variable = "ssm:SessionDocumentAccessCheck"
      values   = ["true"]
    }
  }

  statement {
    sid       = "PortForwardDocument"
    effect    = "Allow"
    actions   = ["ssm:StartSession"]
    resources = ["arn:aws:ssm:${var.region}::document/AWS-StartPortForwardingSession"]
  }

  # 자기가 연 세션만 닫고 이어 붙인다. IAM 사용자는 세션 ID 가 사용자 이름으로 시작한다
  statement {
    sid       = "OwnSessions"
    effect    = "Allow"
    actions   = ["ssm:TerminateSession", "ssm:ResumeSession"]
    resources = ["arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:session/$${aws:username}-*"]
  }

  # 역할로 들어오면 aws:username 이 없다. 세션에 붙는 태그로 자기 세션을 가린다
  statement {
    sid       = "OwnRoleSessions"
    effect    = "Allow"
    actions   = ["ssm:TerminateSession", "ssm:ResumeSession"]
    resources = ["arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:session/*"]

    condition {
      test     = "StringLike"
      variable = "ssm:resourceTag/aws:ssmmessages:session-id"
      values   = ["$${aws:userid}"]
    }
  }

  statement {
    sid    = "ReadDevAppLogs"
    effect = "Allow"
    actions = [
      "logs:FilterLogEvents",
      "logs:GetLogEvents",
      "logs:DescribeLogStreams",
      "logs:StartLiveTail",
    ]
    resources = [
      "arn:aws:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/${var.project}/dev/app",
      "arn:aws:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/${var.project}/dev/app:*",
    ]
  }

  # 콘솔의 Logs Insights 가 쿼리를 이 그룹에만 건다
  statement {
    sid     = "QueryDevAppLogs"
    effect  = "Allow"
    actions = ["logs:StartQuery", "logs:GetLogGroupFields"]
    resources = [
      "arn:aws:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/${var.project}/dev/app",
      "arn:aws:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/${var.project}/dev/app:*",
    ]
  }

  # 계정 단위 호출이라 그룹을 좁히지 못한다. 목록과 쿼리 결과만 보이고 내용은 위 문장들이 정한다
  statement {
    sid    = "ListLogGroups"
    effect = "Allow"
    actions = [
      "logs:DescribeLogGroups",
      "logs:GetQueryResults",
      "logs:StopQuery",
      "logs:DescribeQueries",
      "logs:DescribeQueryDefinitions",
      "logs:GetLogRecord",
    ]
    resources = ["*"]
  }

  statement {
    sid     = "ReadTeamDbPassword"
    effect  = "Allow"
    actions = ["ssm:GetParameter"]
    resources = [
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/${var.project}/dev/team-db-password",
      # 개발 Grafana 의 팀 공용 보기 계정(team) 비밀번호다 (개발 서버 문서 11장)
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/${var.project}/dev/grafana-team-password",
      # 개발 앱의 기본 계정 비밀번호 넷(superadmin, demo-admin, demo-owner, scenario)이다. 해시(-password-hash)는 끝이 달라 걸리지 않는다
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/${var.project}/dev/account-*-password",
    ]
  }

  statement {
    sid       = "DecryptViaSsm"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = ["arn:aws:kms:${var.region}:${data.aws_caller_identity.current.account_id}:key/*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_group_policy" "dev_team" {
  name   = "dev-logs-and-db"
  group  = aws_iam_group.dev_team.name
  policy = data.aws_iam_policy_document.dev_team.json
}

resource "aws_iam_user" "dev_team" {
  for_each = toset(var.dev_team_members)
  name     = "${var.project}-dev-${each.key}"

  tags = {
    Purpose = "dev server logs and db"
    Owner   = each.key
  }
}

resource "aws_iam_user_group_membership" "dev_team" {
  for_each = aws_iam_user.dev_team
  user     = each.value.name
  groups   = [aws_iam_group.dev_team.name]
}

output "dev_team_users" {
  description = "키를 발급할 팀원 IAM 사용자 이름"
  value       = { for k, u in aws_iam_user.dev_team : k => u.name }
}

/*
 * Organization 의 팀원이 자기 계정에서 넘어오는 역할이다 (런치캐치_개발서버.md 10장).
 * 권한은 위 IAM 사용자와 같은 정책이다. 키를 나눠 줄 필요가 없고, 자격 증명은 최대 4시간짜리 임시다.
 *
 * 신뢰는 아래 계정 ID 에만 준다. 같은 Organization 이어도 목록에 없는 계정은 넘어오지 못한다.
 * 계정 ID 는 저장소가 PUBLIC 이라 terraform.tfvars(커밋하지 않는다)에만 둔다.
 * 루트 사용자는 역할을 넘어올 수 없다. 팀원은 자기 계정의 IAM 사용자로 넘어온다.
 */
variable "dev_team_accounts" {
  description = "개발 서버 역할로 넘어올 팀원 계정. 키는 알아보기 쉬운 이름, 값은 12자리 계정 ID"
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for id in values(var.dev_team_accounts) : can(regex("^[0-9]{12}$", id))])
    error_message = "계정 ID 는 12자리 숫자다."
  }
}

/*
 * 비우면 조직 조건 없이 위 계정 목록만으로 신뢰한다.
 * 2026-10-31 에 AWS 조직을 해제해 팀원 계정이 어느 조직에도 없다. 옛 조직 ID 를 요구하면 아무도 역할을 맡지 못한다.
 * 팀원 계정을 다시 한 조직에 모으면 그 조직 ID 를 넣는다. 목록의 계정이 다른 조직으로 옮겨 가면 막는다.
 */
variable "organization_id" {
  description = "팀원 계정이 속한 Organization. 비우면 계정 목록만으로 신뢰한다"
  type        = string
  default     = ""

  validation {
    condition     = var.organization_id == "" || can(regex("^o-[a-z0-9]{10,32}$", var.organization_id))
    error_message = "organization_id 는 비우거나 o- 로 시작하는 조직 ID 여야 한다."
  }
}

data "aws_iam_policy_document" "dev_team_trust" {
  count = length(var.dev_team_accounts) > 0 ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = [for id in values(var.dev_team_accounts) : "arn:aws:iam::${id}:root"]
    }

    dynamic "condition" {
      for_each = var.organization_id == "" ? [] : [var.organization_id]

      content {
        test     = "StringEquals"
        variable = "aws:PrincipalOrgID"
        values   = [condition.value]
      }
    }
  }
}

resource "aws_iam_role" "dev_team" {
  count = length(var.dev_team_accounts) > 0 ? 1 : 0

  name               = "${var.project}-dev-team"
  assume_role_policy = data.aws_iam_policy_document.dev_team_trust[0].json

  # DB 포트 포워딩을 오래 열어 두는 경우가 있어 기본 1시간보다 길게 둔다
  max_session_duration = 14400

  tags = {
    Purpose = "dev server logs and db"
  }
}

resource "aws_iam_role_policy" "dev_team" {
  count = length(var.dev_team_accounts) > 0 ? 1 : 0

  name   = "dev-logs-and-db"
  role   = aws_iam_role.dev_team[0].id
  policy = data.aws_iam_policy_document.dev_team.json
}

output "dev_team_role_arn" {
  description = "팀원이 ~/.aws/config 의 role_arn 에 넣는 값"
  value       = length(var.dev_team_accounts) > 0 ? aws_iam_role.dev_team[0].arn : ""
}

output "dev_team_switch_role_url" {
  description = "팀원이 콘솔에서 누르는 역할 전환 링크"
  value       = length(var.dev_team_accounts) > 0 ? "https://signin.aws.amazon.com/switchrole?account=${data.aws_caller_identity.current.account_id}&roleName=${aws_iam_role.dev_team[0].name}&displayName=lunchcatch-dev" : ""
}
