defmodule HalC2.ProviderVersionsPropTest do
  @moduledoc """
  The order `HalC2.ProviderUpdates.newer?/2` gives release versions: "newer" is a strict
  total order (one of two versions is newer, or they are the same version, never both),
  it is transitive, a version reads back from what it prints, and prerelease
  identifiers rank by code point and numerically however long the number is. The
  function is pure, so these are plain `forall`s.
  """

  use ExUnit.Case, async: true
  use PropCheck

  import HalC2.ProviderUpdates, only: [newer?: 2]

  # Prerelease identifiers as npm names them: hyphens inside, numbers too long for a
  # float, capitals before lower case.
  defp identifier do
    oneof([
      let(n <- non_neg_integer(), do: Integer.to_string(n * 9_007_199_254_740_993)),
      let(n <- range(0, 20), do: Integer.to_string(n)),
      # Text starts with a letter, so it is never a number with a leading zero.
      let(
        chars <- resize(8, list(oneof([range(?a, ?c), range(?A, ?C), ?-, range(?0, ?3)]))),
        do: "x" <> to_string(chars)
      )
    ])
  end

  defp semver do
    let {major, minor, patch, pre} <-
          {range(0, 3), range(0, 3), range(0, 3), resize(3, list(identifier()))} do
      base = "#{major}.#{minor}.#{patch}"
      if pre == [], do: base, else: base <> "-" <> Enum.join(pre, ".")
    end
  end

  defp dotted do
    let parts <- resize(4, vector(2, range(0, 12))) do
      Enum.join(parts, ".")
    end
  end

  defp versions, do: oneof([semver(), dotted()])

  property "of two versions at most one is newer, and none is newer than itself",
    numtests: HalC2.Prop.numtests(200) do
    forall {a, b} <- {versions(), versions()} do
      not (newer?(a, b) and newer?(b, a)) and not newer?(a, a)
    end
  end

  property "newer is transitive, and two versions that neither is newer than agree on every third",
    numtests: HalC2.Prop.numtests(300) do
    forall {a, b, c} <- {versions(), versions(), versions()} do
      implies_transitive = not (newer?(a, b) and newer?(b, c)) or newer?(a, c)
      tied = not (not newer?(a, b) and not newer?(b, a)) or newer?(a, c) == newer?(b, c)
      implies_transitive and tied
    end
  end

  # Numbers that fit `Version` (it rejects numeric identifiers past 53 bits), text kept
  # to what its parser takes.
  # A small alphabet, so one prerelease often extends another (`alpha` and `alpha.1`).
  defp oracle_semver do
    let {major, minor, patch, pre} <-
          {range(0, 1), range(0, 1), range(0, 1),
           resize(3, list(oneof(["0", "1", "11", "2", "a", "b", "B", "ab"])))} do
      base = "#{major}.#{minor}.#{patch}"
      if pre == [], do: base, else: base <> "-" <> Enum.join(pre, ".")
    end
  end

  property "newer agrees with Version.compare on semver strings Version can parse",
    numtests: HalC2.Prop.numtests(300) do
    forall {a, b} <- {oracle_semver(), oracle_semver()} do
      case {Version.parse(a), Version.parse(b)} do
        {{:ok, va}, {:ok, vb}} -> newer?(a, b) == (Version.compare(va, vb) == :gt)
        _ -> true
      end
    end
  end

  property "a semantic version reads back from what it prints, whole",
    numtests: HalC2.Prop.numtests(200) do
    forall v <- semver() do
      {:ok, parsed} = HalC2.ProviderUpdates.parse_semver(v)

      HalC2.ProviderUpdates.print_semver(parsed) == v and
        HalC2.ProviderUpdates.parse_semver(HalC2.ProviderUpdates.print_semver(parsed)) ==
          {:ok, parsed}
    end
  end

  property "prereleases that differ after a second hyphen are different, ranked by their whole name",
    numtests: HalC2.Prop.numtests(200) do
    forall {a, b} <- {range(0, 1_000_000), range(0, 1_000_000)} do
      a == b or
        (newer?("1.4.0-nightly-#{a}", "1.4.0-nightly-#{b}") == "nightly-#{a}" > "nightly-#{b}" and
           newer?("1.4.0-nightly-#{a}", "1.4.0-nightly-#{b}") !=
             newer?("1.4.0-nightly-#{b}", "1.4.0-nightly-#{a}"))
    end
  end

  property "numeric prerelease identifiers keep their precision",
    numtests: HalC2.Prop.numtests(200) do
    forall {n, step} <- {non_neg_integer(), range(1, 5)} do
      low = 9_007_199_254_740_992 + n

      newer?("1.0.0-rc.#{low + step}", "1.0.0-rc.#{low}") and
        not newer?("1.0.0-rc.#{low}", "1.0.0-rc.#{low + step}")
    end
  end

  property "prerelease text ranks by code point, capitals before lower case",
    numtests: HalC2.Prop.numtests(200) do
    forall {upper, lower} <- {range(?A, ?Z), range(?a, ?z)} do
      newer?("1.0.0-" <> <<lower>>, "1.0.0-" <> <<upper>>) and
        not newer?("1.0.0-" <> <<upper>>, "1.0.0-" <> <<lower>>)
    end
  end
end
