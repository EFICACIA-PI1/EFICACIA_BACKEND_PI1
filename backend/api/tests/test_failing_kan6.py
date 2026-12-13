def test_kan6_ci_should_fail():
    """Prueba intencionalmente fallante para verificar bloqueo de CI en PR."""
    assert False, "Esta prueba debe fallar para demostrar que el CI bloquea el PR."
