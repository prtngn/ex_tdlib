defmodule ExTDLib.UnitTest do
  use ExUnit.Case, async: true

  doctest ExTDLib.Codec
  doctest ExTDLib.Error
  doctest ExTDLib.Auth
  doctest ExTDLib.Schema
  doctest ExTDLib.Messages

  alias ExTDLib.{Codec, RateLimit, TL}

  describe "TL parser" do
    test "parses objects, functions, vectors and descriptions" do
      text = """
      int64 = Int64;
      vector {t:Type} # [ t ] = Vector t;

      //@description A position @list The list @order Order
      chatPosition list:ChatList order:int64 ids:vector<vector<int64>> = ChatPosition;

      ---functions---

      //@description Returns the current user
      getMe = User;
      """

      assert [pos, me] = TL.parse(text)
      assert pos.name == "chatPosition"
      assert pos.kind == :object
      assert pos.description == "A position"
      assert pos.fields == [{"list", "ChatList"}, {"order", "int64"}, {"ids", {:vector, {:vector, "int64"}}}]

      assert me == %{
               name: "getMe",
               kind: :function,
               fields: [],
               result: "User",
               description: "Returns the current user"
             }
    end

    test "the bundled schema is TDLib 1.8.71" do
      assert ExTDLib.Schema.tdlib_version() == "1.8.71"
      assert ExTDLib.Schema.method?("setTdlibParameters")
      assert ExTDLib.Schema.object?("authorizationStateWaitCode")
      refute ExTDLib.Schema.method?("authorizationStateWaitCode")
      assert {"database_encryption_key", "bytes"} in ExTDLib.Schema.lookup("setTdlibParameters").fields
    end
  end

  describe "codec" do
    test "converts nested int64 fields, including inside lists" do
      json =
        ~s({"@type":"chats","chat_ids":[1,2],"positions":[{"@type":"chatPosition","order":"-5","list":{"@type":"chatListMain"}}]})

      assert {:ok, %{"positions" => [%{"order" => -5}], "chat_ids" => [1, 2]}} = Codec.decode(json)
      assert {:ok, %{"positions" => [%{"order" => "-5"}]}} = Codec.decode(json, :string)
    end

    test "keeps unknown types as raw maps" do
      assert {:ok, %{"@type" => "somethingNew", "order" => "1", "x" => %{"y" => "2"}}} =
               Codec.decode(~s({"@type":"somethingNew","order":"1","x":{"y":"2"}}))
    end

    test "prepares requests in the caller and splices @extra" do
      assert {:ok, "getMe", body} = Codec.prepare(%{"@type": :getMe, "@extra": 5})
      assert Jason.decode!(IO.iodata_to_binary(Codec.with_extra(body, 7))) == %{"@type" => "getMe", "@extra" => 7}
      assert Jason.decode!(IO.iodata_to_binary(Codec.without_extra(body))) == %{"@type" => "getMe"}
      assert {:error, {:invalid_request, :missing_type}} = Codec.prepare(%{"x" => 1})
      assert {:error, {:invalid_request, _}} = Codec.prepare(%{"@type" => "x", "pid" => self()})
    end

    test "leaves non-numeric strings in int64 fields alone" do
      assert %{"order" => "abc"} = Codec.normalize_int64(%{"@type" => "chatPosition", "order" => "abc"})
    end
  end

  describe "rate limit" do
    test "allows up to the limit at once, then waits for the window" do
      {0, e} = RateLimit.reserve([], 0, 100, 300, 30_000)
      {0, e} = RateLimit.reserve(e, 10, 100, 300, 30_000)
      {0, e} = RateLimit.reserve(e, 20, 100, 300, 30_000)
      {wait, e} = RateLimit.reserve(e, 30, 100, 300, 30_000)
      assert wait == 30_000 - 30
      {wait, _} = RateLimit.reserve(e, 40, 100, 300, 30_000)
      assert wait == 30_010 - 40
    end

    test "expires old bookings" do
      {0, e} = RateLimit.reserve([], 0, 300, 300, 1_000)
      assert {0, _} = RateLimit.reserve(e, 1_001, 300, 300, 1_000)
    end
  end

  describe "parameters" do
    @base [name: :x, api_id: 1, api_hash: "h", database_directory: "/tmp/x", database_encryption_key: "k"]

    test "encryption key is mandatory" do
      assert {:error, {:missing_option, :database_encryption_key}} =
               ExTDLib.Client.build_parameters(Keyword.delete(@base, :database_encryption_key))

      assert {:error, {:invalid_option, :database_encryption_key, _}} =
               ExTDLib.Client.build_parameters(Keyword.put(@base, :database_encryption_key, ""))
    end

    test "the key is base64-encoded for TDLib and api_id must be an integer" do
      assert {:ok, %{"database_encryption_key" => "aw==", "api_id" => 1}} = ExTDLib.Client.build_parameters(@base)
      assert {:error, {:invalid_option, :api_id, _}} = ExTDLib.Client.build_parameters(Keyword.put(@base, :api_id, "1"))
    end
  end

  describe "native" do
    test "artifact names and urls are versioned" do
      assert ExTDLib.Native.artifact_name("x86_64-linux-gnu") ==
               "tdlib_port-#{ExTDLib.Native.port_version()}-tdlib-1.8.71-x86_64-linux-gnu.tar.gz"

      assert ExTDLib.Native.artifact_url("x86_64-linux-gnu") =~ "/releases/download/port-v"
      assert ExTDLib.Native.current_target() =~ ~r/^\w+-/
    end
  end
end
