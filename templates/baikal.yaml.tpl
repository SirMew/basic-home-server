# Rendered by homeserver.sh. Do not edit the rendered copy in /etc/homeserver/pods;
# edit this template (or homeserver.conf) and re-run: sudo ./homeserver.sh pods
apiVersion: v1
kind: Pod
metadata:
  name: baikal-prod
  labels:
    app: baikal-prod
spec:
  restartPolicy: Always
  containers:
    - name: baikal
      image: ${BAIKAL_IMAGE}
      imagePullPolicy: IfNotPresent
      ports:
        - containerPort: 80
          hostPort: ${BAIKAL_PORT}
          hostIP: 127.0.0.1          # only Caddy can reach it
          protocol: TCP
      env:
        - name: BAIKAL_SERVERNAME
          value: "${TS_HOST}"
      volumeMounts:
        - name: baikal-config
          mountPath: /var/www/baikal/config
        - name: baikal-data
          mountPath: /var/www/baikal/Specific
  volumes:
    - name: baikal-config
      hostPath:
        path: ${BAIKAL_CONFIG_DIR}
        type: Directory
    - name: baikal-data
      hostPath:
        path: ${BAIKAL_DATA_DIR}
        type: Directory
