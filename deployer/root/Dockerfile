# The image at the root of the listing's repository,
# us-docker.pkg.dev/spacelift-public/spacelift-gcp-kubernetes-byol.
#
# Google Cloud Marketplace expects a Kubernetes app to have its main image at
# the root of the repository, and deployer/schema.yaml declares it (the image
# with the empty name). Spacelift's own images are pulled from oci.spacelift.io
# with the customer's credentials, so nothing runs this image. It holds only
# our LICENSE: an image with no layers at all is not accepted by every
# registry.
#
# Like the deployer image, it is pushed with two tags, the track and the
# version (7.4 and 7.4.0), and with the product's service name annotation in
# its manifest.
FROM scratch
COPY LICENSE /LICENSE
