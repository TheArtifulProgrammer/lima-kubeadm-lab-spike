# Rendered per control plane by clusters-up.sh: @IP@, @NAME@, @KUBE_VERSION@.
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
localAPIEndpoint:
  advertiseAddress: @IP@
  bindPort: 6443
nodeRegistration:
  name: @NAME@
  kubeletExtraArgs:
  - name: node-ip
    value: "@IP@"
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
kubernetesVersion: v@KUBE_VERSION@
controlPlaneEndpoint: "@IP@:6443"
networking:
  podSubnet: 10.244.0.0/16
  serviceSubnet: 10.96.0.0/12
apiServer:
  certSANs:
  - "@IP@"
  - "@NAME@"
---
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
cgroupDriver: systemd
