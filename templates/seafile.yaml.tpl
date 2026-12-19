# Rendered by homeserver.sh (contains passwords: the rendered copy is root-only, mode 600).
# MariaDB and Seafile share one pod, so Seafile reaches the database on 127.0.0.1.
apiVersion: v1
kind: Pod
metadata:
  name: seafile-stack
  labels:
    app: seafile-stack
spec:
  restartPolicy: Always
  containers:
    - name: mariadb
      image: ${MARIADB_IMAGE}
      imagePullPolicy: IfNotPresent
      env:
        - name: MARIADB_ROOT_PASSWORD
          value: "${MARIADB_ROOT_PASSWORD}"
        - name: MARIADB_DATABASE
          value: seafile
        - name: MARIADB_USER
          value: seafile
        - name: MARIADB_PASSWORD
          value: "${MARIADB_PASSWORD}"
        - name: TZ
          value: "${HS_TZ}"
      volumeMounts:
        - name: mariadb-data
          mountPath: /var/lib/mysql

    - name: seafile
      # seafile-mc bundles Memcached. This template uses the 11.x environment
      # variable names; Seafile 12+ uses different ones and needs Redis.
      image: ${SEAFILE_IMAGE}
      imagePullPolicy: IfNotPresent
      env:
        - name: DB_HOST
          value: "127.0.0.1"
        - name: DB_PORT
          value: "3306"
        - name: DB_ROOT_PASSWD
          value: "${MARIADB_ROOT_PASSWORD}"
        - name: DB_USER
          value: "seafile"
        - name: DB_PASSWORD
          value: "${MARIADB_PASSWORD}"
        - name: SEAFILE_SERVER_PROTOCOL
          value: "https"
        - name: SEAFILE_SERVER_HOSTNAME
          value: "${TS_HOST}"
        - name: SEAFILE_ADMIN_EMAIL
          value: "${SEAFILE_ADMIN_EMAIL}"
        - name: SEAFILE_ADMIN_PASSWORD
          value: "${SEAFILE_ADMIN_PASSWORD}"
        - name: TIME_ZONE
          value: "${HS_TZ}"
      ports:
        - containerPort: 80
          hostPort: ${SEAFILE_PORT}
          hostIP: 127.0.0.1          # only Caddy can reach it
          protocol: TCP
      volumeMounts:
        - name: seafile-data
          mountPath: /shared
  volumes:
    - name: mariadb-data
      hostPath:
        path: ${SEAFILE_MARIADB_DIR}
        type: Directory
    - name: seafile-data
      hostPath:
        path: ${SEAFILE_SHARED_DIR}
        type: Directory
