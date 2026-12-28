require "./jose_keys"

# The public halves of `JoseKeys` as an issuer publishes them (RFC 7517), by the alg each signs.
module JoseJwks
  MEMBERS = {
    "RS256" => %("kty":"RSA","e":"AQAB","n":"jcV1Iuz3CbqaDjQmPgbw277Gtrv8LMOBL-J7G0pMCYbSzLJ2rMwExBCBBj388VO7qS2YZEocEgvxHVZ23vNVm000RqjADpdWznosEa_rcLBQT3KLLN18d11Upza_cW7pmvdD0LJ3v938p7qFEGLCjtOrrEtYxdNAleay1QGJCevMJEIgARB6KKgOzlefqnyKtmLMeLmguAEnXPANaumaictF_N7b8VEbf1OB0CEng1McAhjcR7vH_DFEWF27jVT_jRuoqqYL5gr4mRJgFrssGR9V1CS73W5qieX98BVijBSfvuUcaNI6URP1exB4-8KDCn7O41XcjqPUQoTrq0utMw"),
    "ES256" => %("kty":"EC","crv":"P-256","x":"NC3lluhyoFe8n7ipXfXxda8BJhY1NZonDxSvwPZGwQw","y":"aZr7EoeuhBhpdRW92BX-vR8SFud7RjKMVCualyTxutQ"),
    "ES384" => %("kty":"EC","crv":"P-384","x":"baB1JvaWlh9w9ooiF_NEtHPTFJrJMRKG7AIm07mq6VrTzbOk8R4Fi1vrumBymA3_","y":"e4HcIr2_cqX2ZQ-7D8r_OvW3iRT-WmJLk9-UpLb2YCLNtZHfm6xaVAKQbARAQMtj"),
    "ES512" => %("kty":"EC","crv":"P-521","x":"ABrp0_zF5Mr85NAj53hfo6HYlhjxYcfRAtlt149U01brZxy358WoHltN3wGsGfSp14z8AEVsvYb_Tj5j_drNcW-O","y":"AeCBMHqVdnDEzC2rObuboVLzofji8abvTjY1TdaWygQe7OfZSs5VCQBg0HWdyYzk4-kn1q8NvY2FiRTSPi4X8SwJ"),
    "EdDSA" => %("kty":"OKP","crv":"Ed25519","x":"11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo"),
  }

  PEMS = {
    "RS256" => JoseKeys::RSA_PUB, "ES256" => JoseKeys::EC256_PUB, "ES384" => JoseKeys::EC384_PUB,
    "ES512" => JoseKeys::EC521_PUB, "EdDSA" => JoseKeys::ED25519_PUB,
  }

  PRIVATE = {
    "RS256" => JoseKeys::RSA, "ES256" => JoseKeys::EC256, "ES384" => JoseKeys::EC384,
    "ES512" => JoseKeys::EC521, "EdDSA" => JoseKeys::ED25519,
  }

  # A set of the keys for `algs`, in that order.
  def self.set(*algs : String) : String
    keys = algs.map { |alg| %({#{MEMBERS[alg]},"use":"sig","kid":"#{alg}"}) }
    %({"keys":[#{keys.join(',')}]})
  end
end
