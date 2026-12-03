# Platforma on AWS EKS

Two ways to deploy Platforma on a new EKS cluster. Both create the same cluster, controllers and Platforma release. Walkthrough: [Quick start on AWS](https://docs.platforma.bio/installation/kubernetes/quick-start-aws).

| Path | Use when | Guide |
|------|----------|-------|
| **CloudFormation** | You want one Console-driven stack, deployed by CodeBuild. | [cloudformation/](cloudformation/README.md) |
| **Terraform / OpenTofu** | You manage infrastructure as code and want to read, diff and adapt the deployment. | [terraform/](terraform/README.md) |

Both create and own a new EKS cluster end to end. For a cluster you already manage, use the manual install in [cloudformation/advanced-installation.md](cloudformation/advanced-installation.md).
