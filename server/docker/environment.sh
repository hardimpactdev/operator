#!/usr/bin/env bash
# The image's defaults; an explicitly set value wins, including an empty one.
export OPERATOR_SERVER_DATA=${OPERATOR_SERVER_DATA-/data}
export OPERATOR_ENGINE_ADMIN_TOKEN_FILE=${OPERATOR_ENGINE_ADMIN_TOKEN_FILE-/data/admin-token}
export OPERATOR_ADDRESSES_FROM_REQUEST=${OPERATOR_ADDRESSES_FROM_REQUEST-true}
export OPERATOR_SERVER_PLATFORM_URL=${OPERATOR_SERVER_PLATFORM_URL-http://127.0.0.1:12332}
