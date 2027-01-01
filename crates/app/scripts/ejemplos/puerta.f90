! Sube cuando el jugador se acerca y baja cuando se va.
subroutine al_actualizar(yo, segundos)
  use edilpir
  integer, intent(in) :: yo
  real, intent(in) :: segundos
  real, parameter :: alto = 2.2, cerca = 3, deprisa = 3
  real, pointer :: m(:)
  real :: quiere, paso

  m => memoria(yo)
  quiere = 0
  if (distancia(yo, jugador()) < cerca + m(1)) quiere = alto
  paso = sign(min(deprisa * segundos, abs(quiere - m(1))), quiere - m(1))
  m(1) = m(1) + paso
  call mover(yo, 0.0, paso, 0.0)
end subroutine
