defmodule Brando.Test.S3MultipartStub do
  @moduledoc """
  The S3 endpoint for ExAws, answering a multipart upload: only the socket is
  replaced. `Application.put_env(:ex_aws, :http_client, Brando.Test.S3MultipartStub)`.
  """
  @behaviour ExAws.Request.HttpClient

  @impl true
  def request(:post, url, _body, _headers, _opts) do
    if String.contains?(url, "uploads") and not String.contains?(url, "uploadId"),
      do: {:ok, %{status_code: 200, headers: [], body: initiated()}},
      else: {:ok, %{status_code: 200, headers: [], body: completed()}}
  end

  def request(:put, _url, _body, _headers, _opts),
    do: {:ok, %{status_code: 200, headers: [{"ETag", ~s("etag")}], body: ""}}

  def request(_method, _url, _body, _headers, _opts), do: {:ok, %{status_code: 200, headers: [], body: ""}}

  defp initiated,
    do:
      ~s(<?xml version="1.0"?><InitiateMultipartUploadResult><Bucket>testbucket</Bucket><Key>k</Key><UploadId>up1</UploadId></InitiateMultipartUploadResult>)

  defp completed,
    do:
      ~s(<?xml version="1.0"?><CompleteMultipartUploadResult><Location>l</Location><Bucket>testbucket</Bucket><Key>k</Key><ETag>"etag"</ETag></CompleteMultipartUploadResult>)
end
