RSpec.describe "Azure VM Image Builder example" do
  let(:template) { JSON.parse(File.read(File.expand_path("../../../../../examples/image-builder-linux.json", __dir__))) }
  let(:builder) { template.fetch("resources").fetch("imageBuilder").fetch("properties") }

  it "requires both versions to contain three non-negative 32-bit integer components" do
    expect(template.fetch("languageVersion")).to eq("2.0")
    %w{sourceVersion destinationVersion}.each do |parameter|
      expect(template.fetch("parameters").fetch(parameter)).to eq("$ref" => "#/definitions/galleryVersion")
    end
    type = template.fetch("definitions").fetch("galleryVersion")
    expect(type).to include("type" => "object", "additionalProperties" => false)
    %w{major minor patch}.each do |component|
      expect(type.fetch("properties").fetch(component)).to eq("type" => "int", "minValue" => 0, "maxValue" => 2_147_483_647)
    end
  end

  it "builds exact source and destination version IDs from the corresponding parameters" do
    {
      "sourceVersion" => builder.dig("source", "imageVersionId"),
      "destinationVersion" => builder.dig("distribute", 0, "galleryImageId"),
    }.each do |parameter, id|
      ref = "parameters('#{parameter}')"
      expect(id).to eq("[resourceId(#{ref}.subscriptionId, #{ref}.resourceGroup, 'Microsoft.Compute/galleries/images/versions', " \
        "#{ref}.gallery, #{ref}.image, format('{0}.{1}.{2}', #{ref}.major, #{ref}.minor, #{ref}.patch))]")
    end
  end

  it "requires guest validation before distribution and excludes the result from latest" do
    expect(builder.fetch("validate")).to include("continueDistributeOnFailure" => false, "sourceValidationOnly" => false)
    expect(builder.dig("validate", "inVMValidations", 0)).to include("type" => "Shell", "inline" => "[parameters('validationCommands')]")
    expect(builder.dig("distribute", 0)).to include("type" => "SharedImage", "excludeFromLatest" => true)
  end
end
