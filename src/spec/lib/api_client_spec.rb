require "rails_helper"

RSpec.describe ApiClient do
  def response(code: 200, type: "application/json", body: "{}")
    double(code: code, headers: { "content-type" => type }, body: body)
  end

  it "parses JSON with symbolized keys" do
    allow(HTTParty).to receive(:get).and_return(response(body: '{"a":1}'))
    expect(described_class.get_json("https://x")).to eq(a: 1)
  end

  it "rejects a non-JSON answer such as a bot-check page" do
    allow(HTTParty).to receive(:get).and_return(response(code: 403, type: "text/html", body: "<!DOCTYPE html>"))
    expect { described_class.get_json("https://x") }.to raise_error(ApiClient::Error, /HTTP 403/)
  end

  it "retries network timeouts" do
    calls = 0
    allow(HTTParty).to receive(:get) do
      calls += 1
      raise Net::OpenTimeout if calls < 3
      response(body: '{"ok":true}')
    end
    expect(described_class.get_json("https://x", wait: 0)).to eq(ok: true)
    expect(calls).to eq(3)
  end
end
