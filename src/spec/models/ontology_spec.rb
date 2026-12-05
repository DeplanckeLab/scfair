require "rails_helper"

RSpec.describe Ontology do
  describe ".read_data_version" do
    def obo(content)
      Tempfile.create(["ontology", ".obo"]).tap { |f| f.write(content); f.flush }.path
    end

    it "reads the data-version header" do
      path = obo("format-version: 1.2\ndata-version: releases/2026-10-01/pato.obo\n\n[Term]\nid: PATO:1\n")
      expect(described_class.read_data_version(path)).to eq("releases/2026-10-01/pato.obo")
    end

    it "falls back to the date header" do
      path = obo("format-version: 1.2\ndate: 05:02:2021 13:48\n\n[Term]\ndata-version: not a header\n")
      expect(described_class.read_data_version(path)).to eq("date: 05:02:2021 13:48")
    end
  end

  it "selects ontologies by key" do
    described_class.create!(key: "pato", name: "PATO", url: "http://x/pato.obo", position: 2)
    described_class.create!(key: "cl", name: "CL", url: "http://x/cl.obo", position: 1)

    expect(described_class.selected(nil).pluck(:key)).to eq(%w[cl pato])
    expect(described_class.selected("pato").pluck(:key)).to eq(["pato"])
  end
end
