# AI-Driven Development and Operations: Closed-Loop Cloud Infrastructure Automation

## 1. Project Overview

This project implements an AI-assisted development and operations (AIDev-AIOps) system using Amazon Web Services, Terraform, GitHub, and generative AI. The objective is to demonstrate how AI agents can identify and correct problems during software development and respond to operational incidents after deployment.

The system consists of two interconnected AWS CodePipeline workflows. The **AIDev pipeline** uses an OpenCode AI coding agent to review Terraform infrastructure code, identify security problems, and propose corrections before deployment. The **AIOps pipeline** monitors a deployed AWS Lambda application, automatically investigates operational anomalies using an Amazon Bedrock-powered AI agent, and prepares infrastructure changes to address the identified problems.

Both pipelines incorporate human approval gates and automated email notifications through Amazon SNS. This approach combines AI-driven automation with human oversight, allowing AI agents to investigate and propose changes without independently authorizing infrastructure deployments.

The infrastructure and pipelines are implemented using Terraform, with GitHub providing version control and AWS CodeBuild performing validation and deployment.

## 2. Demonstration Scenario

The demonstration follows the lifecycle of a simple AWS Lambda application, from infrastructure development through deployment, operational monitoring, incident detection, and remediation.

**Phase 1: AI-Assisted Development**

A developer pushes Terraform infrastructure code to the GitHub `develop` branch. The code intentionally contains an overly permissive IAM policy that grants unrestricted actions and resource access.

The push automatically triggers the AIDev pipeline. An OpenCode AI coding agent examines the Terraform configuration, identifies the security issue, and modifies the policy to restrict permissions to those required by the Lambda application. The proposed configuration undergoes Terraform validation.

An SNS email summarizes the AI's findings and proposed changes. After a human reviewer approves the correction, CodePipeline deploys the validated application using Terraform.

**Phase 2: Operational Incident**

The application is initially deployed with a reserved concurrency limit of two simultaneous Lambda executions. This intentionally constrained configuration represents an application whose allocated capacity is insufficient for increased demand.

A simulated workload sends ten concurrent requests to the application. Because only two executions can run simultaneously, the remaining requests experience throttling.

Amazon CloudWatch detects the throttled invocations and changes the application's throttling alarm to the ALARM state.

**Phase 3: AI-Driven Investigation and Remediation**

The CloudWatch alarm triggers an Amazon EventBridge rule, which invokes a dedicated AIOps investigation Lambda.

The investigation agent uses an Amazon Bedrock-hosted language model and AWS monitoring tools to examine Lambda concurrency settings and CloudWatch metrics. It identifies insufficient reserved concurrency as the cause of the throttling and recommends increasing the limit.

The agent saves an incident report to Amazon S3 and automatically initiates a separate remediation pipeline.

The remediation pipeline validates the investigation, prepares the proposed Terraform configuration change, and sends an SNS email containing the AI diagnosis, observed metrics, and recommended concurrency.

After human approval, Terraform deploys the remediation, increasing reserved concurrency from two to ten.

**Phase 4: Recovery Verification**

The same ten-request concurrent load test is repeated after remediation. Successful processing of all ten requests demonstrates that the updated concurrency configuration can handle the simulated workload without the throttling observed previously.

The demonstration illustrates a complete development-to-operations feedback loop: AI-assisted implementation, human-reviewed deployment, continuous monitoring, automated AI investigation, human-approved remediation, and verification of operational recovery.

## 3. Design Rationale

The demonstration intentionally uses two distinct infrastructure problems.

The unrestricted IAM policy is an **implementation-time security anti-pattern** that an AI coding agent can identify before deployment. Restricting permissions to the resources required by the application demonstrates the principle of least privilege.

The insufficient Lambda concurrency configuration is an **operational capacity problem** that becomes apparent under increased workload. The AIOps agent uses observed performance metrics to recommend a targeted infrastructure change.

In a production environment, an existing concurrency allocation may become insufficient as traffic patterns or workload requirements change. The demonstration uses a deliberately low value of two to make this behavior reproducible and observable.

Together, these scenarios demonstrate how AI-assisted development and AI-driven operations can complement each other while preserving human control over infrastructure changes.

## 4. System Configuration and Implementation

### 4.1 Technologies and Environment

The project was implemented using Terraform, Python, GitHub, and AWS services. All AWS resources are deployed in `us-east-1`.

| Component | Configuration |
|---|---|
| Infrastructure as Code | Terraform 1.17.3 |
| AWS Provider | AWS Provider 6.x (bootstrap) |
| AI Model | GPT-OSS 120B (`openai.gpt-oss-120b-1:0`) |
| Model Provider | Amazon Bedrock |
| AI Coding Framework | OpenCode CLI 2.5.1 |
| CodeBuild Environment | AWS Standard 7.0, Node.js 22, Python 3.12 |
| Application | AWS Lambda, Python 3.12 |
| CI/CD | AWS CodePipeline and CodeBuild |
| Monitoring | CloudWatch and EventBridge |
| Notifications | Amazon SNS |
| Storage | Amazon S3 |
| Version Control | GitHub (`main` and `develop`) |

### 4.2 AIDev Implementation

The `aiops-aidev` pipeline automatically triggers when code is pushed to the `develop` branch.

OpenCode reviews the Terraform configuration, identifies the intentionally unrestricted IAM policy, and generates a least-privilege correction. Terraform validates the modified code before requesting human approval through CodePipeline and SNS. Approved changes are deployed using CodeBuild.

**Agent configuration (`opencode.json`):**

| Agent | Permissions |
|---|---|
| `reviewer` | Read-only; maximum 6 steps |
| `fixer` | May edit only `app/main.tf`; maximum 12 steps |

The pipeline invokes the `fixer` agent.

**AIDev prompt (`buildspec.yml`):**

> Act as an infrastructure security engineer. Inspect app/main.tf and app/lambda_function.py. Identify the most serious confirmed security problem in the application's Terraform configuration. Implement the smallest safe correction directly in app/main.tf. Preserve existing Terraform resource types, resource names, and dependency references. Modify permissions within existing IAM policy resources rather than replacing them with AWS-managed policies. Scope permissions to the specific resources required by the application wherever possible. Do not modify other files or deploy infrastructure. Explain the correction.

### 4.3 AIOps Implementation

The `aiops-incident-investigator` Lambda is automatically invoked when CloudWatch detects throttled requests. The alarm evaluates the Lambda `Throttles` metric every 60 seconds and triggers when throttling exceeds zero.

The investigation agent uses Amazon Bedrock and three custom read-only tools:

| Tool | Purpose |
|---|---|
| `get_lambda_concurrency` | Read reserved concurrency |
| `get_lambda_configuration` | Inspect Lambda configuration |
| `get_lambda_metric` | Query CloudWatch performance metrics |

**AIOps system prompt (`bootstrap/aiops_agent.py`):**

> You are a read-only AIOps investigation agent. Your job is to diagnose a real AWS Lambda throttling alarm, not to change infrastructure. Use the available AWS tools to investigate: inspect reserved concurrency, actual throttling and invocation metrics, and function status. Distinguish observed facts from hypotheses. CloudWatch data can arrive late. If evidence is insufficient, recommend null, not a speculative fix. Only propose an integer reserved_concurrent_executions between 1 and 100 when justified. Never recommend IAM changes, never say a remediation has been applied, and never attempt to change AWS resources. Finish with ONLY a JSON object containing: diagnosis (string), evidence (array of strings), recommended_reserved_concurrency (integer or null), rationale (string), verification_plan (string).

The agent examines real AWS metrics and saves its findings to S3. A valid recommendation automatically starts `aiops-remediation`, which retrieves the secure Terraform baseline from `main`, prepares the concurrency change, and requests human approval before deployment.

### 4.4 Agent Integration and Security

Both agents use **GPT-OSS 120B through Amazon Bedrock**, but perform different tasks.

- **AIDev:** OpenCode modifies Terraform source code within restricted file permissions.
- **AIOps:** A custom Python agent uses Bedrock Converse tool calling and Boto3 to investigate live AWS metrics.

No external MCP servers, custom agent skill packages, or knowledge bases are configured. The agents use repository source code and live AWS monitoring data as their information sources.

Separate IAM roles restrict investigation, preparation, and deployment permissions. Terraform state is stored in an encrypted, versioned S3 bucket with state locking.

Both pipelines use SNS to email AI-generated summaries and direct approval links. **Human approval is required before either pipeline deploys infrastructure changes.**

The complete agent prompts, tool definitions, and configuration settings are included in the GitHub repository.

## 5. Testing and Results

The AIDev and AIOps pipelines were tested successfully in AWS.

| Test | Result |
|---|---|
| GitHub push triggers AIDev | Passed |
| AI identifies and corrects insecure IAM permissions | Passed |
| Terraform validation and human approval | Passed |
| Approved application deployment | Passed |
| CloudWatch detects Lambda throttling | Passed |
| AIOps agent investigates and recommends remediation | Passed |
| AI-generated SNS approval notifications | Passed |
| Approved Terraform remediation deployment | Passed |

### Performance Results

A load test sent 10 concurrent requests to the Lambda application.

| Metric | Before remediation | After remediation |
|---|---|---|
| Reserved concurrency | 2 | 10 |
| Successful requests | 2 | 10 |
| Throttled requests | 8 | 0 |
| Success rate | 20% | 100% |

The AIOps agent correctly identified insufficient reserved concurrency and recommended increasing the limit to 10. Following human approval and Terraform deployment, all 10 requests completed successfully.

**Conclusion:** The system demonstrated a working AI-assisted development and operations workflow with automated detection, AI-generated corrections, human approval, and successful recovery.

## 6. References

1. HashiCorp. *Terraform Configuration Language.* https://developer.hashicorp.com/terraform/language

2. HashiCorp. *Terraform S3 Backend and State Locking.* https://developer.hashicorp.com/terraform/language/backend/s3

3. Amazon Web Services. *AWS CodePipeline: GitHub Connections and Manual Approval Actions.*
   - https://docs.aws.amazon.com/codepipeline/latest/userguide/connections-github.html
   - https://docs.aws.amazon.com/codepipeline/latest/userguide/approvals.html

4. Amazon Web Services. *AWS CodeBuild Build Specification Reference.* https://docs.aws.amazon.com/codebuild/latest/userguide/build-spec-ref.html

5. Amazon Web Services. *AWS Lambda Reserved Concurrency.* https://docs.aws.amazon.com/lambda/latest/dg/configuration-concurrency.html

6. Amazon Web Services. *Amazon CloudWatch Alarms and EventBridge Integration.* https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/cloudwatch-and-eventbridge.html

7. Amazon Web Services. *Amazon Bedrock: Converse API and Tool Use.* https://docs.aws.amazon.com/bedrock/latest/userguide/tool-use-client-side.html

8. Amazon Web Services. *Security Best Practices in AWS IAM.* https://docs.aws.amazon.com/IAM/latest/UserGuide/best-practices.html

9. OpenCode. *Agent Configuration and Permissions.*
   - https://opencode.ai/docs/agents/
   - https://opencode.ai/docs/permissions

10. Francomb, M. (2026). *AIDev-AIOps Closed-Loop Infrastructure Project.* GitHub repository: https://github.com/MFrancomb1/aiops-closed-loop

*Documentation accessed December 14, 2026.*