# Rendered once per node by clusters-up.sh: @X@ (instance), @NODE@ (node name).
# A server (agnhost netexec) and a curl client pinned to one node, and one Service per node,
# so every ClusterIP check is deterministically cross-node.
apiVersion: v1
kind: Pod
metadata:
  name: echo-@X@
  labels:
    app: echo
    node: "@X@"
spec:
  nodeName: @NODE@
  tolerations:
  - operator: Exists
  terminationGracePeriodSeconds: 1
  containers:
  - name: server
    image: registry.k8s.io/e2e-test-images/agnhost:2.53
    args: ["netexec", "--http-port=8080"]
    ports:
    - containerPort: 8080
    readinessProbe:
      httpGet:
        path: /hostname
        port: 8080
      periodSeconds: 2
  - name: client
    image: docker.io/curlimages/curl:8.16.0
    command: ["sh", "-c", "while true; do sleep 3600; done"]
---
apiVersion: v1
kind: Service
metadata:
  name: echo-@X@
spec:
  selector:
    app: echo
    node: "@X@"
  ports:
  - port: 80
    targetPort: 8080
