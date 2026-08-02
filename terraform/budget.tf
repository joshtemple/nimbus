# Budget alert.
#
# This NOTIFIES, it does not cap. GCP budgets cannot stop spend -- the actual control is the
# NimbusIdleWatchdog scheduled task in nimbus-startup.ps1, which shuts the rig down after ~20
# minutes with no Moonlight client connected. This is the backstop for everything the watchdog
# cannot see (a runaway Packer bake, orphaned disks, cross-region egress).
#
# Requires billingbudgets.googleapis.com, enabled 2026-08-02.

resource "google_billing_budget" "nimbus" {
  billing_account = var.billing_account
  display_name    = "Nimbus monthly budget"

  budget_filter {
    projects = ["projects/${data.google_project.nimbus.number}"]
  }

  amount {
    specified_amount {
      currency_code = "USD"
      units         = tostring(var.budget_amount_usd)
    }
  }

  # 50% is the useful one: at $30/month it fires around the point where a forgotten VM has been
  # running for roughly a day, which is early enough to act on.
  threshold_rules {
    threshold_percent = 0.5
  }
  threshold_rules {
    threshold_percent = 0.9
  }
  threshold_rules {
    threshold_percent = 1.0
  }

  all_updates_rule {
    monitoring_notification_channels = [google_monitoring_notification_channel.budget_email.id]
    disable_default_iam_recipients   = false
  }
}

data "google_project" "nimbus" {
  project_id = var.project
}

resource "google_monitoring_notification_channel" "budget_email" {
  display_name = "Nimbus budget alerts"
  type         = "email"
  labels = {
    email_address = var.budget_alert_email
  }
}
