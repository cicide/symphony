defmodule SymphonyElixir.SlackClientTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Slack.Client

  test "sends only a bounded outbound notification payload" do
    parent = self()

    request_fun = fn opts ->
      send(parent, {:request, opts})
      {:ok, %{status: 200, body: "ok"}}
    end

    webhook = "https://hooks.slack.com/services/T000/B000/secret"
    assert {:ok, client} = Client.new(webhook, request_fun: request_fun)
    refute inspect(client) =~ webhook

    assert :ok =
             Client.deliver(client, :draft_pr_ready, %{
               title: "ROUTE-7",
               summary: "Draft pull request is ready for review",
               dashboard_url: "https://symphony.home.arpa/jobs/7",
               resource_url: "https://github.com/example/route-planner/pull/7",
               delivery_id: "7ac0d978-4d75-4a18-a187-586cad9dcdad"
             })

    assert_receive {:request, opts}
    assert opts[:method] == :post
    assert opts[:url] == webhook
    assert opts[:redirect] == false
    assert opts[:receive_timeout] == 30_000
    assert opts[:connect_options] == [timeout: 30_000]
    assert opts[:request_timeout] == 30_000
    assert opts[:compressed] == false
    assert opts[:decode_body] == false
    assert opts[:raw] == true
    assert opts[:retry] == false
    assert opts[:json]["text"] =~ "Draft PR ready"
    assert Jason.encode!(opts[:json]) =~ "7ac0d978-4d75-4a18-a187-586cad9dcdad"
    refute inspect(opts[:json]) =~ "/services/T000"
  end

  test "neutralizes Slack markup and mass mentions" do
    parent = self()

    request_fun = fn opts ->
      send(parent, {:request, opts})
      {:ok, %{status: 200}}
    end

    assert {:ok, client} = Client.new("https://hooks.slack.com/services/T/B/secret", request_fun: request_fun)

    assert :ok =
             Client.deliver(client, :job_failed, %{
               title: "<!channel> failure",
               summary: "@everyone inspect <https://evil.example|click>"
             })

    assert_receive {:request, opts}
    encoded = Jason.encode!(opts[:json])
    refute encoded =~ "<!channel>"
    refute encoded =~ "@everyone"
    refute encoded =~ "<https://evil.example|click>"
  end

  test "rejects inbound-style events and untrusted links" do
    assert {:ok, client} =
             Client.new("https://hooks.slack.com/services/T/B/secret", request_fun: fn _opts -> flunk("unexpected request") end)

    assert {:error, :unsupported_slack_event} = Client.deliver(client, :merge, %{})

    assert {:error, {:invalid_slack_url, :dashboard_url}} =
             Client.deliver(client, :job_failed, %{
               title: "ROUTE-8",
               summary: "failed",
               dashboard_url: "javascript:alert(1)"
             })
  end

  test "requires an official HTTPS Slack webhook host and redacts response bodies" do
    assert {:error, :invalid_slack_webhook_url} = Client.new("http://hooks.slack.com/services/T/B/secret")
    assert {:error, :invalid_slack_webhook_url} = Client.new("https://evil.example/services/T/B/secret")

    gov_webhook = "https://hooks.slack-gov.com/services/T/B/secret"
    assert {:ok, gov_client} = Client.new(gov_webhook, request_fun: fn _opts -> {:ok, %{status: 200}} end)
    refute inspect(gov_client) =~ gov_webhook

    assert {:ok, client} =
             Client.new("https://hooks.slack.com/services/T/B/secret",
               request_fun: fn _opts -> {:ok, %{status: 429, body: "potential secret"}} end
             )

    assert {:error, {:slack_status, 429}} =
             Client.deliver(client, :job_blocked, %{title: "ROUTE-9", summary: "waiting"})

    secret = "provider-secret-response"

    assert {:ok, failed_client} =
             Client.new("https://hooks.slack.com/services/T/B/secret",
               request_fun: fn _opts -> {:error, {:transport_failure, secret}} end
             )

    result = Client.deliver(failed_client, :job_blocked, %{title: "ROUTE-9", summary: "waiting"})
    assert result == {:error, :slack_request_failed}
    refute inspect(result) =~ secret
  end
end
