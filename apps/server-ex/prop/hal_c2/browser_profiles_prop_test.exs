defmodule HalC2.BrowserProfilesPropTest do
  @moduledoc """
  The laws of a profile's cookie jar (`HalC2.BrowserProfiles.merge/3`): every
  cookie offered is counted as written or skipped, identities stay unique,
  writing a list in two halves is writing it whole, and writing what the jar
  already holds changes nothing. The merge holds no state, so these are plain
  `forall`s.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.BrowserProfiles

  @now ~U[2030-01-01 00:00:00Z]

  property "every cookie offered is written or skipped, and identities stay unique",
    numtests: HalC2.Prop.numtests(100),
    max_size: 12 do
    forall {jar, cookies} <- {cookies(), cookies()} do
      {merged, imported, skipped, _domains} =
        BrowserProfiles.merge(normalized(jar), cookies, @now)

      identities = Enum.map(merged, &{&1["name"], &1["domain"], &1["path"]})

      imported + skipped == length(cookies) and
        identities == Enum.uniq(identities)
    end
  end

  property "writing in two halves is writing whole",
    numtests: HalC2.Prop.numtests(100),
    max_size: 12 do
    forall {first, second} <- {cookies(), cookies()} do
      {whole, wi, ws, _} = BrowserProfiles.merge([], first ++ second, @now)
      {half, hi, hs, _} = BrowserProfiles.merge([], first, @now)
      {halved, hi2, hs2, _} = BrowserProfiles.merge(half, second, @now)

      whole == halved and wi == hi + hi2 and ws == hs + hs2
    end
  end

  property "writing what the jar holds changes nothing",
    numtests: HalC2.Prop.numtests(100),
    max_size: 12 do
    forall cookies <- cookies() do
      {jar, _, _, _} = BrowserProfiles.merge([], cookies, @now)
      {again, imported, skipped, _} = BrowserProfiles.merge(jar, jar, @now)

      again == jar and imported == length(jar) and skipped == 0
    end
  end

  property "a write never drops a cookie it did not name",
    numtests: HalC2.Prop.numtests(100),
    max_size: 12 do
    forall {held, offered} <- {cookies(), cookies()} do
      jar = normalized(held)
      {merged, _, _, _} = BrowserProfiles.merge(jar, offered, @now)
      held_ids = MapSet.new(jar, &{&1["name"], &1["domain"], &1["path"]})
      merged_ids = MapSet.new(merged, &{&1["name"], &1["domain"], &1["path"]})

      MapSet.subset?(held_ids, merged_ids)
    end
  end

  # A jar as `merge/3` keeps it, from untrusted input like any other.
  defp normalized(cookies), do: BrowserProfiles.merge([], cookies, @now) |> elem(0)

  defp cookies, do: resize(8, list(cookie()))

  defp cookie do
    let {name, domain, path, extra} <-
          {oneof(~w(a b c)), oneof(["a.example", ".b.example", "c.example", ""]),
           oneof(["/", "/x", "no-slash"]),
           oneof([
             %{},
             %{"sameSite" => "lax"},
             %{"sameSite" => "whenever"},
             %{"expiresAt" => "2020-01-01T00:00:00Z"},
             %{"expiresAt" => "2040-01-01T00:00:00Z"},
             %{"secure" => true, "httpOnly" => true}
           ])} do
      Map.merge(
        %{"name" => name, "value" => "v", "domain" => domain, "path" => path},
        extra
      )
    end
  end
end
