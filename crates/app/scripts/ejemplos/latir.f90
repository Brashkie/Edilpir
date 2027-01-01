! Gira, y crece y mengua. Se enciende cuando el jugador está cerca.
subroutine al_actualizar(yo, segundos)
  use edilpir
  integer, intent(in) :: yo
  real, intent(in) :: segundos
  real, pointer :: m(:)
  real :: grande

  m => memoria(yo)
  m(1) = m(1) + segundos
  call girar(yo, 0.0, 60 * segundos, 0.0)

  grande = 1 + 0.1 * abs(sin(3 * m(1)))
  call poner_tamano(yo, grande, grande, grande)

  call brillar(yo, merge(4.0, 0.0, distancia(yo, jugador()) < 3))
end subroutine
