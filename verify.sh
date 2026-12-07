#!/usr/bin/env bash
IMG=registry.stack4ops.com/stack4ops/images/zot
D=$(crane digest $IMG:latest)
echo "index: $D"

crane manifest $IMG:latest | jq -r '.mediaType, (.manifests[] | "\(.platform.architecture) \(.digest)")'
crane validate --remote $IMG:latest

echo

crane ls $IMG | sort

echo

oras discover --format json $IMG@$D | jq .            # einmal die Form ansehen
# und dann schlüsselunabhängig:
for s in $D $(crane manifest $IMG:latest | jq -r '.manifests[].digest'); do
  echo "== $s"
  oras discover --format json $IMG@$s \
    | jq -r '(.manifests // .referrers // .referrer // [])[] | .artifactType'
done

echo

cosign verify --key cosign.pub --insecure-ignore-tlog $IMG@$D | jq '.[0].optional'
for c in $(crane manifest $IMG:latest | jq -r '.manifests[].digest'); do
  cosign verify --key cosign.pub --insecure-ignore-tlog $IMG@$c >/dev/null && echo "sig ok $c"
  cosign verify-attestation --key cosign.pub --insecure-ignore-tlog --type cyclonedx $IMG@$c >/dev/null && echo "att ok $c"
done

echo




