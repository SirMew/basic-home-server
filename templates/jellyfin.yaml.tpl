# Rendered by homeserver.sh. Edit the template, not the rendered copy.
apiVersion: v1
kind: Pod
metadata:
  name: jellyfin-prod
  labels:
    app: jellyfin-prod
spec:
  restartPolicy: Always
  containers:
    - name: jellyfin
      image: ${JELLYFIN_IMAGE}
      imagePullPolicy: IfNotPresent
      ports:
        - containerPort: 8096
          hostPort: ${JELLYFIN_PORT}
          hostIP: 127.0.0.1          # only Caddy can reach it
          protocol: TCP
          name: http
      env:
        - name: TZ
          value: "${HS_TZ}"
        - name: JELLYFIN_PublishedServerUrl
          value: "${BASE_URL}"
        - name: JELLYFIN_SERVER_NAME
          value: "Jellyfin"
      volumeMounts:
        - name: config
          mountPath: /config
        - name: cache
          mountPath: /cache
        - name: movies
          mountPath: /movies
        - name: shows
          mountPath: /shows
      resources:
        requests:
          cpu: "500m"
          memory: "1Gi"
        limits:
          cpu: "2"
          memory: "4Gi"
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: false
        runAsNonRoot: false
  volumes:
    - name: config
      hostPath:
        path: ${JELLYFIN_CONFIG_DIR}
        type: Directory
    - name: cache
      hostPath:
        path: ${JELLYFIN_CACHE_DIR}
        type: Directory
    - name: movies
      hostPath:
        path: ${MEDIA_MOVIES}
        type: Directory
    - name: shows
      hostPath:
        path: ${MEDIA_SHOWS}
        type: Directory
