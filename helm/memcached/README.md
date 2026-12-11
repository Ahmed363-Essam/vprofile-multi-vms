to  run a mamcaches 

# 1. Check the rendered YAML against the cluster (catches errors like the one above)
helm template memcached helm/memcached -f envs/dev/memcached-values.yaml | kubectl apply --dry-run=server -f -

# 2. Install (or upgrade, if it already exists)
helm upgrade --install memcached helm/memcached -f envs/dev/memcached-values.yaml --wait

# 3. Check it
helm list
kubectl get pod,svc -l app.kubernetes.io/instance=memcached

# 4. Test that memcached answers
kubectl run mc-test --rm -it --image=busybox:1.36 --restart=Never -- \
  sh -c 'echo stats | nc -w 2 mc01 11211 | head -5'