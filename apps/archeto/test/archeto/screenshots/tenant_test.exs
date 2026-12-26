defmodule Archeto.Screenshots.TenantTest do
  use ExUnit.Case, async: true

  alias Archeto.Screenshots.Config
  alias Archeto.Screenshots.Tenant

  defp config(url, extra \\ %{}) do
    login =
      Map.merge(
        %{"kind" => "none", "tenants" => ["harbor", "clinic"], "tenant_url" => url},
        extra
      )

    struct!(Config, login: login)
  end

  @entry %{tenant: "clinic", steps: []}

  describe "a tenant_url with {{path}}" do
    @url "/c/{{tenant}}{{path}}"

    test "rewrites a path for the shot's tenant, else the default tenant" do
      config = config(@url, %{"default_tenant" => "harbor"})

      assert Tenant.path(config, @entry, "/ward") == "/c/clinic/ward"
      assert Tenant.path(config, %{@entry | tenant: nil}, "/ward") == "/c/harbor/ward"
      assert Tenant.path(config, @entry, "/") == "/c/clinic/"
      assert Tenant.visit_path(config, @entry, "/ward") == nil
    end

    test "keeps the path's own query and fragment after the template's" do
      assert Tenant.path(config(@url), @entry, "/ward?tab=1#beds") == "/c/clinic/ward?tab=1#beds"

      assert Tenant.path(config("{{path}}?tenant={{tenant}}"), @entry, "/ward?tab=1#beds") ==
               "/ward?tenant=clinic&tab=1#beds"
    end

    test "{{return_to}} is the path, URL-encoded" do
      url = "/c/{{tenant}}{{path}}?from={{return_to}}"
      assert Tenant.path(config(url), @entry, "/ward") == "/c/clinic/ward?from=%2Fward"
    end

    test "rewrites goto steps and no other step" do
      entry = %{
        @entry
        | steps: [
            %{"action" => "goto", "path" => "/beds"},
            %{"action" => "click", "selector" => "a[href='/beds']"}
          ]
      }

      assert [%{"action" => "goto", "path" => "/c/clinic/beds"}, click] =
               Tenant.steps(config(@url), entry)

      assert click == Enum.at(entry.steps, 1)
    end
  end

  describe "a tenant_url without {{path}}" do
    @visit "/switch-tenant/{{tenant}}?return_to={{return_to}}"

    test "leaves paths and goto steps alone and gives the path to visit once" do
      entry = %{@entry | steps: [%{"action" => "goto", "path" => "/beds"}]}

      assert Tenant.path(config(@visit), entry, "/ward") == "/ward"
      assert Tenant.steps(config(@visit), entry) == entry.steps

      assert Tenant.visit_path(config(@visit), entry, "/ward?tab=1") ==
               "/switch-tenant/clinic?return_to=%2Fward%3Ftab%3D1"
    end
  end

  test "no tenant_url, or no tenant for the shot, changes nothing" do
    plain = %Config{}
    untenanted = %{@entry | tenant: nil}

    for {config, entry} <- [{plain, @entry}, {config("/c/{{tenant}}{{path}}"), untenanted}] do
      assert Tenant.path(config, entry, "/ward") == "/ward"
      assert Tenant.visit_path(config, entry, "/ward") == nil
    end

    assert Tenant.visit_path(config("/s/{{tenant}}"), untenanted, "/ward") == nil
  end
end
