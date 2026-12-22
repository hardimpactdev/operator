<?php

it('serves the login page', function () {
    $this->get('/login')->assertStatus(200);
});
