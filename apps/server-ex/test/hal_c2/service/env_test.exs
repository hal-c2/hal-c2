defmodule HalC2.Service.EnvTest do
  @moduledoc "How `service.env` is read (`HalC2.Service.Env`)."

  use ExUnit.Case, async: true

  alias HalC2.Service.Env

  test "plain, exported, commented and spaced lines" do
    assert Env.parse("""
           # proxy
           HTTPS_PROXY=http://proxy:3128
             export NO_PROXY = localhost,10.0.0.0/8   # the office
           COLOR=#fff
           EMPTY=
           NOTE= # nothing
           not a variable
           1BAD=x
           HTTPS_PROXY=http://later:3128
           """) == %{
             "HTTPS_PROXY" => "http://later:3128",
             "NO_PROXY" => "localhost,10.0.0.0/8",
             "COLOR" => "",
             "EMPTY" => "",
             "NOTE" => ""
           }
  end

  # Upstream #35976: a PEM key or certificate is a quoted value over many lines.
  test "a quoted value keeps its lines, whatever they look like" do
    pem = "-----BEGIN KEY-----\nMIIB=\nFAKE=1 # not a comment\n-----END KEY-----\n"

    for quote <- [~s("), "'", "`"] do
      assert Env.parse("A=1\nPEM=#{quote}#{pem}#{quote}\nB=2\n") ==
               %{"A" => "1", "PEM" => pem, "B" => "2"}
    end

    assert Env.parse("PEM=\"one\r\ntwo\"\r\nB=2\r\n") == %{"PEM" => "one\ntwo", "B" => "2"}
    # Long enough that a backtracking match would give up.
    long = String.duplicate("0123456789abcdef\n", 20_000)
    assert Env.parse(~s(CERTS="#{long}")) == %{"CERTS" => long}
  end

  test "escapes are read in double quotes only" do
    assert Env.parse(~S"""
           DOUBLE="a\nb \"c\" d\\n \$HOME"
           SINGLE='a\nb "c"'
           BARE=C:\new
           """) == %{
             "DOUBLE" => "a\nb \"c\" d\\n \\$HOME",
             "SINGLE" => ~S(a\nb "c"),
             "BARE" => ~S(C:\new)
           }
  end

  test "a quote that never closes is part of its line" do
    assert Env.parse("A=\"open\nB=2\n") == %{"A" => "\"open", "B" => "2"}
  end

  describe "vars/1" do
    @describetag :tmp_dir

    test "leaves out what the service sets for itself", %{tmp_dir: dir} do
      home = {:mc, dir}
      assert Env.vars(home) == {:ok, %{}}
      File.mkdir_p!(Path.join(dir, "config"))

      File.write!(Env.path(home), """
      PATH=/nowhere
      Path=/nowhere
      HAL_C2_MC_HOME=/nowhere
      HAL_C2_MC_HOST=0.0.0.0
      RELEASE_ROOT=/nowhere
      HAL_C2_MC_PORT=4001
      """)

      assert Env.vars(home) == {:ok, %{"HAL_C2_MC_PORT" => "4001"}}
    end

    test "names a file it cannot read", %{tmp_dir: dir} do
      File.mkdir_p!(Env.path({:mc, dir}))
      assert {:error, message} = Env.vars({:mc, dir})
      assert message =~ "service.env cannot be read"
    end
  end
end
